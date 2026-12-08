import Foundation
import LibraryStore
import MediaCore

extension DownloadManager {
    /// Starts whatever can start now, oldest first, within the transfer limits; marks the rest
    /// with what they wait for.
    func pump() {
        let state = network.state
        var nextRetry: Date?
        for record in records where !inFlight.contains(record.id) {
            switch record.status {
            case .queued, .waiting:
                break
            default:
                continue
            }
            if !state.isReachable {
                setWaiting(record, .network)
                continue
            }
            if state.isExpensive, !allowsCellular() {
                setWaiting(record, .wifi)
                continue
            }
            if let due = retryAt[record.id], due > now() {
                nextRetry = min(nextRetry ?? due, due)
                continue
            }
            let isAudio = record.item.type == .track
            let running = records.filter { inFlight.contains($0.id) && ($0.item.type == .track) == isAudio }.count
            guard running < (isAudio ? policy.maxAudioTransfers : policy.maxVideoTransfers) else { continue }
            retryAt[record.id] = nil
            inFlight.insert(record.id)
            Task { await begin(record.id) }
        }
        scheduleWake(at: nextRetry)
    }

    private func setWaiting(_ record: DownloadRecord, _ reason: DownloadWaitReason) {
        guard record.status != .waiting(reason) else { return }
        // A back-off keeps its own reason until it is due; the network is what holds it now.
        update(record.id) { $0.status = .waiting(reason) }
    }

    private func scheduleWake(at date: Date?) {
        wake?.cancel()
        guard let date else { return }
        let delay = max(0, date.timeIntervalSince(now()))
        wake = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.pump()
        }
    }

    /// Prepares a download (its server, its details, its file's address) and sends its next piece.
    func begin(_ id: String) async {
        let token = generation[id, default: 0]
        let isCurrent = { [weak self] in self?.generation[id, default: 0] == token && self?.inFlight.contains(id) == true }
        guard var record = self[id] else { return }
        do {
            let backend = try await backend(record.itemID.serverID)
            if record.part == nil {
                let detail = try await backend.item(record.itemID)
                guard isCurrent() else { return }
                guard let part = detail.item.media.first?.parts.first else {
                    return fail(id, code: "DL-NOFILE", message: "This title has no file to download.")
                }
                record = update(id) { record in
                    record.detail = detail
                    record.partID = part.id
                    if record.bytesExpected == nil { record.bytesExpected = part.size }
                } ?? record
            }
            guard let part = record.part else {
                return fail(id, code: "DL-NOFILE", message: "This title has no file to download.")
            }
            keepArtwork(of: record, from: backend)
            keepSubtitles(of: record, from: backend)
            if record.conversionID == nil, record.bytesWritten == 0 {
                record = settleQuality(id) ?? record
            }
            let source: PlaybackSource
            if record.quality.isOriginal {
                source = try await backend.downloadSource(for: part)
            } else {
                guard let conversion = try await convert(id, backend: backend, isCurrent: isCurrent) else { return }
                source = try await backend.convertedSource(conversion)
                record = self[id] ?? record
            }
            guard isCurrent() else { return }
            let expected = record.bytesExpected ?? record.quality.estimatedSize(duration: record.item.duration ?? 0)
            if let expected, let free = await files.freeSpace(),
               free < expected - record.bytesWritten + policy.storageMargin {
                inFlight.remove(id)
                update(id) { $0.status = .waiting(.storage) }
                return
            }
            guard isCurrent() else { return }
            update(id) { $0.status = .downloading }
            sendPiece(id, source: source)
        } catch let error as MediaError {
            guard isCurrent() else { return }
            Self.logger.info("A download couldn't start: \(String(describing: error), privacy: .public)")
            switch error {
            case .notFound:
                fail(id, code: "DL-404", message: "This title is no longer on its server.")
            case .unsupported:
                fail(id, code: "DL-UNSUPPORTED", message: "This title can't be downloaded.")
            case .decoding:
                // An answer we can't read won't change by waiting: a few tries, then a visible failure.
                retry(id, reason: .retry)
            default:
                // The server can't be reached or answered badly: try again later.
                retry(id, reason: .server)
            }
        } catch {
            guard isCurrent() else { return }
            retry(id, reason: .server)
        }
    }

    /// Settles what the title needs, now that its details are known: a video already at or below
    /// the chosen bitrate, or a song already compressed, downloads as the original.
    private func settleQuality(_ id: String) -> DownloadRecord? {
        guard let record = self[id] else { return nil }
        let quality = record.quality.effective(for: record.item)
        guard quality != record.quality || (!quality.isOriginal && record.bytesExpected != nil) else { return record }
        return update(id) { record in
            record.quality = quality
            // A conversion's length is known only once it is made.
            record.bytesExpected = quality.isOriginal ? record.part?.size : nil
        }
    }

    /// Has the server convert the file, showing its progress, and returns the conversion once
    /// its file is ready; nil when the download was overtaken or stopped.
    private func convert(_ id: String, backend: any MediaServerBackend, isCurrent: () -> Bool) async throws -> String? {
        guard let record = self[id] else { return nil }
        let conversion: String
        if let existing = record.conversionID {
            conversion = existing
        } else {
            let started = try await backend.startConversion(ConversionRequest(item: record.itemID, quality: record.quality))
            guard isCurrent() else {
                await backend.removeConversion(started)
                return nil
            }
            conversion = started
            Self.logger.info("The server is converting a download")
            update(id) { record in
                record.conversionID = started
                record.status = .converting(progress: 0)
            }
        }
        while true {
            let state: ConversionState
            do {
                state = try await backend.conversionState(conversion)
            } catch MediaError.notFound {
                guard isCurrent() else { return nil }
                restartConversion(id)
                return nil
            }
            guard isCurrent() else { return nil }
            switch state {
            case let .converting(progress):
                if self[id]?.status != .converting(progress: progress) {
                    update(id) { $0.status = .converting(progress: progress) }
                }
                try await Task.sleep(for: .seconds(policy.conversionPollInterval))
                guard isCurrent() else { return nil }
            case .ready:
                let media = try await backend.convertedMedia(conversion)
                guard isCurrent() else { return nil }
                update(id) { $0.describeConvertedFile(media) }
                return conversion
            case let .failed(reason):
                Self.logger.info("A conversion failed: \(reason ?? "no reason given", privacy: .public)")
                let detail = reason.map { " (\($0))" } ?? ""
                fail(id, code: "DL-CONVERT", message: "The server couldn't convert this title\(detail).")
                return nil
            }
        }
    }

    /// The server no longer has the conversion (it expired, or was deleted there): ask for it
    /// again from the title's own details. Counts as a failed attempt, so it can't go round forever.
    private func restartConversion(_ id: String) {
        let files = files
        Task { try? await files.truncatePartial(id, to: 0) }
        update(id) { record in
            record.conversionID = nil
            record.partID = nil
            record.bytesWritten = 0
            record.bytesExpected = nil
        }
        retry(id, reason: .retry)
    }

    /// Sends the request for the next piece from the bytes kept.
    private func sendPiece(_ id: String, source: PlaybackSource) {
        guard let record = self[id] else { return }
        sources[id] = source
        receivedBytes[id] = 0
        transport.start(TransferRequest(downloadID: id, source: source, offset: record.bytesWritten,
                                        length: policy.pieceSize, allowsCellular: allowsCellular()))
    }

    func handle(_ event: TransferEvent) async {
        switch event {
        case let .progress(id, offset, received, total):
            guard inFlight.contains(id), self[id]?.bytesWritten == offset else { return }
            // Learnt from the first answer, not when its piece ends: a converted file may be one
            // piece, and its progress would show nothing until it was done.
            if let total, total > 0, self[id]?.bytesExpected != total {
                update(id) { $0.bytesExpected = total }
            }
            // The system reports every few kilobytes: the screen needs a change every megabyte or so.
            let shown = receivedBytes[id] ?? 0
            guard received < shown || received - shown >= 1 << 20 else { return }
            receivedBytes[id] = received
        case let .finished(id, offset, file, total, ignoredRange):
            await finished(id, offset: offset, file: file, total: total, ignoredRange: ignoredRange)
        case let .failed(id, offset, failure):
            // Only the manager cancels, and it sets the status when it does. The cancellation
            // can arrive after the download was started again: it must not stop the new request.
            guard failure != .cancelled, inFlight.contains(id), self[id]?.bytesWritten == offset else { return }
            failed(id, failure)
        }
    }

    private func finished(_ id: String, offset: Int64, file: URL, total: Int64?, ignoredRange: Bool) async {
        let token = generation[id, default: 0]
        guard inFlight.contains(id), let record = self[id], record.bytesWritten == offset else {
            // A piece nobody waits for any more (paused, removed, superseded).
            try? FileManager.default.removeItem(at: file)
            return
        }
        // The server sent the whole file instead of the rest: keep it as the file, from the start.
        let start = ignoredRange ? 0 : offset
        let length: Int64
        do {
            length = try await files.append(file, to: id, at: start)
        } catch {
            guard generation[id, default: 0] == token else { return }
            return failed(id, TransferFailure.from(error))
        }
        guard generation[id, default: 0] == token, inFlight.contains(id) else { return }
        receivedBytes[id] = 0
        let expected = total ?? record.bytesExpected
        let updated = update(id) { record in
            record.bytesWritten = length
            record.bytesExpected = expected
            record.attempts = 0
        }
        guard let updated else { return }
        // Done when the file's length is reached, or when a piece came back short (the file's end).
        let pieceWasShort = length - start < policy.pieceSize
        if let expected, length >= expected {
            await complete(id)
        } else if expected == nil, pieceWasShort || ignoredRange {
            await complete(id)
        } else if let source = sources[id] {
            sendPiece(updated.id, source: source)
        } else {
            inFlight.remove(id)
            update(id) { $0.status = .queued }
            pump()
        }
    }

    private func complete(_ id: String) async {
        guard let record = self[id] else { return }
        let token = generation[id, default: 0]
        do {
            let name = try await files.finish(id, fileExtension: Self.fileExtension(for: record))
            guard generation[id, default: 0] == token else { return }
            inFlight.remove(id)
            sources[id] = nil
            receivedBytes[id] = nil
            update(id) { record in
                record.status = .completed
                record.fileName = name
                record.completedAt = now()
            }
            Self.logger.info("A download finished (\(record.bytesWritten) bytes)")
            // The server keeps a finished conversion until told: it isn't needed any more.
            dropConversion(id)
            // One copy per title: one at another quality, kept to play until now, goes.
            for older in records where older.itemID == record.itemID && older.id != id && older.status == .completed {
                Self.logger.info("A download replaced the copy at another quality")
                remove(older.id)
            }
            if let finished = self[id] {
                Task {
                    guard let backend = try? await backend(finished.itemID.serverID) else { return }
                    keepArtwork(of: finished, from: backend)
                    keepSubtitles(of: finished, from: backend)
                }
            }
        } catch {
            guard generation[id, default: 0] == token else { return }
            failed(id, .local(full: false))
            return
        }
        pump()
    }

    /// Sorts a failed request: wait for the network, retry later, or stop.
    func failed(_ id: String, _ failure: TransferFailure) {
        inFlight.remove(id)
        receivedBytes[id] = 0
        switch failure {
        case .cancelled:
            return
        case .http(status: 404), .http(status: 410):
            // A converted file the server no longer keeps is made again; an original is gone for good.
            if self[id]?.conversionID != nil { return restartConversion(id) }
            fail(id, code: "DL-404", message: "This title is no longer on its server.")
        case .http(status: 403):
            fail(id, code: "DL-403", message: "The server didn't allow this download.")
        case .http(status: 416):
            // The kept bytes don't fit the file (it changed on the server): start it again.
            let files = files
            Task { try? await files.truncatePartial(id, to: 0) }
            update(id) { record in
                record.bytesWritten = 0
                record.bytesExpected = nil
                record.status = .queued
            }
            pump()
        case .http:
            retry(id, reason: .retry)
        case .network:
            if network.state.isReachable {
                retry(id, reason: .retry)
            } else {
                // Starts again when the network is back (`networkChanged`).
                update(id) { $0.status = .waiting(.network) }
            }
        case .local(full: true):
            update(id) { $0.status = .waiting(.storage) }
        case .local(full: false):
            fail(id, code: "DL-DISK", message: "Orpheum couldn't save the file on this device.")
        }
    }

    /// Tries again after a pause that doubles with each failure in a row. Errors stop the download
    /// after `maxAttempts`; a server that doesn't answer (asleep, away) is waited for indefinitely.
    func retry(_ id: String, reason: DownloadWaitReason) {
        inFlight.remove(id)
        guard let record = update(id, { $0.attempts += 1 }) else { return }
        if reason == .retry, record.attempts >= policy.maxAttempts {
            return fail(id, code: "DL-RETRY", message: "Couldn't download this after several tries.")
        }
        retryAt[id] = now().addingTimeInterval(Self.retryDelay(attempt: record.attempts, policy: policy))
        update(id) { $0.status = .waiting(reason) }
        pump()
    }

    func fail(_ id: String, code: String, message: String) {
        dropConversion(id)
        inFlight.remove(id)
        sources[id] = nil
        receivedBytes[id] = nil
        retryAt[id] = nil
        let files = files
        Task { await files.delete(id, fileName: nil) }
        update(id) { record in
            record.status = .failed(DownloadFailure(code: code, message: message))
            record.bytesWritten = 0
            // The saved copy may describe a converted file that no longer exists; trying again
            // must decide the quality from the title's own details, read afresh.
            if !record.quality.isOriginal {
                record.partID = nil
                record.bytesExpected = nil
            }
        }
        Self.logger.info("A download failed: \(code, privacy: .public)")
        pump()
    }

    /// `policy.retryDelay` doubled for each attempt after the first, at most `maxRetryDelay`.
    nonisolated static func retryDelay(attempt: Int, policy: Policy) -> TimeInterval {
        min(policy.maxRetryDelay, policy.retryDelay * pow(2, Double(max(0, attempt - 1))))
    }

    /// The network came or went: requests in flight stop when it is gone (or only cellular is left
    /// and that isn't allowed), keeping their place; waiting ones start when it is back.
    func networkChanged(_ state: NetworkState) {
        let blocked: DownloadWaitReason? = !state.isReachable ? .network : (state.isExpensive && !allowsCellular() ? .wifi : nil)
        if let blocked {
            for id in inFlight {
                generation[id, default: 0] += 1
                transport.cancel(downloadID: id)
                receivedBytes[id] = 0
                update(id) { $0.status = .waiting(blocked) }
            }
            inFlight = []
        }
        pump()
    }

    /// The cellular setting changed.
    public func cellularSettingChanged() {
        networkChanged(network.state)
    }

    /// Tells the server it can forget the download's conversion (stopping it, or deleting its
    /// file), and forgets it here.
    func dropConversion(_ id: String) {
        guard let record = self[id], let conversion = record.conversionID else { return }
        update(id) { $0.conversionID = nil }
        let serverID = record.itemID.serverID
        Task { if let backend = try? await backend(serverID) { await backend.removeConversion(conversion) } }
    }

    /// The file's extension: a conversion's MP4 (`m4a` for music), else the server's file name's,
    /// else its container's.
    static func fileExtension(for record: DownloadRecord) -> String {
        if !record.quality.isOriginal { return record.item.type == .track ? "m4a" : "mp4" }
        if let part = record.part {
            let path = URLComponents(string: part.key)?.path ?? part.key
            let ext = (path as NSString).pathExtension
            if !ext.isEmpty, ext.count <= 5 { return ext.lowercased() }
            if let container = part.container ?? record.item.media.first?.container, !container.isEmpty {
                return container.split(separator: ",").first.map(String.init) ?? container
            }
        }
        return "bin"
    }
}

extension DownloadRecord {
    /// Makes the saved copy describe the converted file, so the planner plans for what is on the
    /// device. The part keeps its ID: that is how the local copy is found when it plays.
    mutating func describeConvertedFile(_ converted: MediaVersion) {
        guard let original = part else { return }
        var file = MediaPart(id: original.id, key: original.key)
        let reported = converted.parts.first
        file.duration = reported?.duration ?? original.duration
        file.container = reported?.container ?? converted.container
        // The conversion carries no subtitles (`subtitles=none`), whatever its description lists:
        // a subtitle listed there would be looked for inside the file. The sidecars are kept as
        // files beside it.
        let streams = (reported?.streams ?? []).filter { $0.kind != .subtitle }
        file.streams = streams + original.streams.filter { $0.kind == .subtitle && $0.isExternal }
        file.hasPreviewThumbnails = original.hasPreviewThumbnails
        var version = converted
        version.parts = [file]
        version.duration = converted.duration ?? original.duration
        detail.item.media = [version]
    }
}
