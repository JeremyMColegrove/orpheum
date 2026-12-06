import CoreMedia
import CoreVideo
import Foundation
import os
import MediaCore
import VideoToolbox

/// Decodes the video with VideoToolbox, so the renderer is given finished frames.
///
/// The renderer could decode the compressed samples itself, but its own decoding is paced lazily:
/// while nothing else on screen redraws it misses about one frame in every 200 ms (dropped before
/// display, with every sample on time), on any frame rate. Decoded frames are shown on time
/// (docs/native-engine.md). This is also how Safari and other players feed the layer.
///
/// Frames come out of the decoder in decode order; `FrameReorder` hands them on in presentation
/// order. `DecodeFailurePolicy` decides when failures mean more than a damaged frame: the session
/// is rebuilt once (and the feed re-seeks), then decoding gives up so another engine can play the
/// file. Frames come out as pictures (`VideoFrame`): the frame stages work on them, and
/// `RendererSink` wraps them for the renderer. Used only on the video feed queue.
final class VideoDecoder {
    typealias Frame = VideoFrame

    enum DecodeError: Error, CustomStringConvertible {
        case cannotCreate(OSStatus)
        /// Frame after frame failed, even after the session was rebuilt.
        case keepsFailing(OSStatus)
        var description: String {
            switch self {
            case let .cannotCreate(status): "the video decoder can't be created (\(status))"
            case let .keepsFailing(status): "the video can't be decoded (\(status))"
            }
        }
    }

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit.Native")

    private var session: VTDecompressionSession?
    private var sessionFormat: CMFormatDescription?
    private var reorder = FrameReorder<Frame>()
    private var failures = DecodeFailurePolicy()
    /// After the session was lost or rebuilt, frames are skipped until the next keyframe.
    private var waitingForKeyframe = false
    /// The session was lost or rebuilt mid-stream: the feed asks for a re-seek where it is, so
    /// the picture doesn't freeze until the next keyframe (`takeResyncRequest`).
    private var resyncRequested = false
    private let collector = Collector()

    /// Frames the decoder refused (corrupt data); counted for the trace.
    var failedFrames: Int { failures.total }
    /// Frames that came out after a later frame was shown (dropped; wrong decode timestamps).
    var misorderedFrames: Int { reorder.misordered }

    deinit { invalidate() }

    /// Decodes one compressed sample. Returns the frames that are now ready, in presentation order.
    /// - Parameter show: false decodes it only as a reference for later frames (before a seek target).
    /// - Throws: when the session can't be made, or frames keep failing after a rebuild.
    func decode(_ sample: CMSampleBuffer, show: Bool) throws -> [Frame] {
        guard let format = CMSampleBufferGetFormatDescription(sample) else { return [] }
        if session == nil || !CMFormatDescriptionEqual(format, otherFormatDescription: sessionFormat) {
            try makeSession(format)
        }
        let isKeyframe = Self.isKeyframe(sample)
        if waitingForKeyframe {
            guard isKeyframe else { return [] }
            waitingForKeyframe = false
        }
        guard let session else { return [] }

        // Synchronous: the output arrives before the call returns. No real-time pacing hint: the
        // frames are wanted ahead of the clock.
        let collector = collector
        collector.reset()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: show ? [] : [._DoNotOutputFrame],
                                                       infoFlagsOut: nil) { status, _, imageBuffer, presentation, duration in
            collector.add(status: status, image: imageBuffer, presentation: presentation, duration: duration)
        }
        var statuses = collector.outputs.map(\.status)
        if status != noErr { statuses.append(status) }

        if statuses.contains(kVTInvalidSessionErr) {
            // The system took the decoder away (GPU change, app in the background): a keyframe
            // restarts it now; otherwise the feed re-seeks here.
            Self.logger.notice("Video decoder session invalidated; restarting")
            invalidate()
            if isKeyframe { return try decode(sample, show: show) }
            waitingForKeyframe = true
            resyncRequested = true
            return []
        }
        for output in collector.outputs where output.status == noErr {
            failures.succeeded()
            if let image = output.image, output.presentation.isValid {
                let frame = VideoFrame(pixels: image, presentation: output.presentation, duration: output.duration)
                let wasTrusting = reorder.trustsDecodeTimes
                if !reorder.insert(frame, start: frame.start), wasTrusting {
                    Self.logger.notice("Decode timestamps out of order; reordering by depth")
                }
            }
        }
        for failure in statuses where failure != noErr {
            switch failures.failed(failure) {
            case .carryOn:
                break
            case .rebuild:
                Self.logger.notice("Video decoder failing (\(failure)); rebuilding the session")
                invalidate()
                waitingForKeyframe = true
                resyncRequested = true
                return []
            case .giveUp:
                throw DecodeError.keepsFailing(failure)
            }
        }
        let decodeTime = CMSampleBufferGetDecodeTimeStamp(sample)
        reorder.fed(decodeTime: decodeTime.isNumeric ? decodeTime.seconds : nil)
        return reorder.release()
    }

    /// True once after the session was lost or rebuilt mid-stream: re-seek at the current position.
    func takeResyncRequest() -> Bool {
        defer { resyncRequested = false }
        return resyncRequested
    }

    /// The frames still held, at the end of the stream (including any the decoder delayed).
    func drain() -> [Frame] {
        if let session {
            VTDecompressionSessionFinishDelayedFrames(session)
            VTDecompressionSessionWaitForAsynchronousFrames(session)
        }
        return reorder.drain()
    }

    /// Forgets everything in flight (a seek).
    func flush() {
        if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) }
        reorder.flush()
        failures.flush()
    }

    func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        sessionFormat = nil
        reorder.flush()
    }

    // MARK: Private

    private func makeSession(_ format: CMFormatDescription) throws {
        invalidate()
        // The decoder's own output format (8-bit for SDR, 10-bit for HDR), in IOSurfaces the
        // display can show directly.
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var specification: [CFString: Any] = [:]
        #if os(macOS)
        specification[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = true
        #endif
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
                                                  decoderSpecification: specification as CFDictionary,
                                                  imageBufferAttributes: attributes as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &session)
        guard status == noErr, let session else { throw DecodeError.cannotCreate(status) }
        self.session = session
        sessionFormat = format
    }

    /// What the decoder's output handler hands back (it is called on the decoding thread, before
    /// the synchronous decode returns).
    private final class Collector: @unchecked Sendable {
        struct Output {
            let status: OSStatus
            let image: CVImageBuffer?
            let presentation: CMTime
            let duration: CMTime
        }
        private let lock = NSLock()
        private var stored: [Output] = []
        var outputs: [Output] { lock.withLock { stored } }

        /// Reused for every frame (one decode at a time, on the feed queue).
        func reset() { lock.withLock { stored.removeAll(keepingCapacity: true) } }

        func add(status: OSStatus, image: CVImageBuffer?, presentation: CMTime, duration: CMTime) {
            lock.withLock { stored.append(Output(status: status, image: image, presentation: presentation, duration: duration)) }
        }
    }

    private static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        return (first[kCMSampleAttachmentKey_NotSync] as? Bool) != true
    }
}
