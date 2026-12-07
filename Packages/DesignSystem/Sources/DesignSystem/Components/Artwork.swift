import SwiftUI

/// Artwork from a URL through `ImagePipeline`, filling its frame. Shows `placeholder` until loaded
/// (and when there's no URL or the load fails).
public struct RemoteImage<Placeholder: View>: View {
    let url: URL?
    let maxPixelSize: Int
    let contentMode: ContentMode
    let placeholder: Placeholder
    @State private var image: CGImage?
    @State private var loadedURL: URL?

    /// `contentMode` `.fit` for title logos (transparent PNGs); `.fill` for artwork.
    public init(url: URL?, maxPixelSize: Int, contentMode: ContentMode = .fill, @ViewBuilder placeholder: () -> Placeholder) {
        self.url = url
        self.maxPixelSize = maxPixelSize
        self.contentMode = contentMode
        self.placeholder = placeholder()
    }

    public var body: some View {
        ZStack {
            if let image = currentImage {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    // A new picture cross-fades over the old one rather than replacing it.
                    .id(ObjectIdentifier(image))
                    .transition(.opacity)
            } else {
                placeholder
            }
        }
        // A failed load tries again when a server connects (`ImageSources`).
        .task(id: Attempt(url: url, generation: ImageSources.shared.generation)) {
            guard let url else {
                image = nil
                loadedURL = nil
                return
            }
            guard loadedURL != url else { return }
            if let cached = ImagePipeline.shared.cachedImage(for: url, maxPixelSize: maxPixelSize) {
                image = cached
                loadedURL = url
                return
            }
            // The picture already showing (an earlier URL for the same thing, such as a playlist's
            // mosaic before a song went in) stays until the new one is ready, then fades into it.
            let loaded = await ImagePipeline.shared.image(for: url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            guard let loaded else { return }
            withAnimation(Motion.imageFade) {
                image = loaded
                loadedURL = url
            }
        }
    }

    private struct Attempt: Equatable {
        let url: URL?
        let generation: Int
    }

    /// A memory-cached image shows in the very first frame, without a placeholder flash; otherwise
    /// the last picture shown, until the new one has loaded.
    private var currentImage: CGImage? {
        if loadedURL != url, let cached = url.flatMap({ ImagePipeline.shared.cachedImage(for: $0, maxPixelSize: maxPixelSize) }) {
            return cached
        }
        return image
    }
}

public extension RemoteImage where Placeholder == ArtworkPlaceholder {
    init(url: URL?, maxPixelSize: Int, systemImage: String = "film") {
        self.init(url: url, maxPixelSize: maxPixelSize) { ArtworkPlaceholder(systemImage: systemImage) }
    }
}

public extension RemoteImage where Placeholder == Color {
    /// Nothing while loading (title logos: the title text shows instead until then).
    init(logo url: URL?, maxPixelSize: Int) {
        self.init(url: url, maxPixelSize: maxPixelSize, contentMode: .fit) { Color.clear }
    }
}

/// A quiet tile for missing artwork.
public struct ArtworkPlaceholder: View {
    let systemImage: String

    public init(systemImage: String = "film") {
        self.systemImage = systemImage
    }

    public var body: some View {
        ZStack {
            Rectangle().fill(Palette.artworkPlaceholder)
            Image(systemName: systemImage)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Palette.textTertiary)
        }
    }
}

/// A thin bar showing how much has been watched.
public struct WatchProgressBar: View {
    let fraction: Double
    @Environment(\.metrics) private var metrics

    public init(_ fraction: Double) {
        self.fraction = fraction
    }

    public var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.black.opacity(0.5))
                Rectangle().fill(Palette.accent)
                    .frame(width: max(3, geometry.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: metrics.progressHeight)
        .accessibilityElement()
        .accessibilityLabel("\(Int((fraction * 100).rounded())) percent watched")
    }
}

/// A small label such as "4K", "DOLBY VISION" or "ATMOS". 4K/8K are filled; the rest outlined.
public struct MediaBadge: View {
    let text: String
    @Environment(\.metrics) private var metrics

    public init(_ text: String) {
        self.text = text
    }

    private var filled: Bool { text == "4K" || text == "8K" }

    public var body: some View {
        Text(text.uppercased())
            .font(.system(size: metrics.badgeSize, weight: .bold))
            .tracking(0.3)
            .lineLimit(1)
            .padding(.horizontal, metrics.badgeSize * 0.5)
            .padding(.vertical, metrics.badgeSize * 0.2)
            .foregroundStyle(filled ? Palette.onPrimary : Palette.text)
            .background {
                if filled {
                    RoundedRectangle(cornerRadius: metrics.badgeRadius).fill(Palette.text)
                } else {
                    RoundedRectangle(cornerRadius: metrics.badgeRadius).strokeBorder(Palette.text.opacity(0.8), lineWidth: 1.5)
                }
            }
            .fixedSize()
    }
}

/// The corner mark on a poster: unplayed (a dot), or a count of unwatched episodes.
public struct UnwatchedMark: View {
    let count: Int?

    public init(count: Int? = nil) {
        self.count = count
    }

    public var body: some View {
        Group {
            if let count, count > 0 {
                Text("\(count)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Palette.accent))
            } else {
                Circle().fill(Palette.accent).frame(width: 10, height: 10)
            }
        }
        .foregroundStyle(Palette.onAccent)
        .shadow(radius: 2)
        .accessibilityLabel(count.map { "\($0) unwatched" } ?? "Unwatched")
    }
}

/// A watched tick on episode stills.
public struct WatchedMark: View {
    @Environment(\.metrics) private var metrics

    public init() {}

    public var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: metrics.captionSize * 0.8, weight: .bold))
            .foregroundStyle(Palette.text)
            .frame(width: metrics.captionSize * 1.6, height: metrics.captionSize * 1.6)
            .background(Palette.background.opacity(0.75), in: Circle())
            .accessibilityLabel("Watched")
    }
}

/// Kept on this device: a small arrow in a circle, on artwork and beside song titles.
public struct DownloadedMark: View {
    var onArtwork = true
    @Environment(\.metrics) private var metrics

    public init(onArtwork: Bool = true) {
        self.onArtwork = onArtwork
    }

    public var body: some View {
        Image(systemName: "arrow.down.circle.fill")
            .font(.system(size: metrics.captionSize * (onArtwork ? 1.1 : 0.9), weight: .semibold))
            .foregroundStyle(onArtwork ? Palette.text : Palette.textSecondary)
            .background {
                if onArtwork { Circle().fill(Palette.background.opacity(0.75)).padding(-2) }
            }
            .accessibilityLabel("Downloaded")
    }
}

/// Artwork with the app's corner radius, an optional progress bar and corner marks: the picture
/// part of every card.
public struct CardArtwork: View {
    let imageURL: URL?
    let aspectRatio: CGFloat
    let maxPixelSize: Int
    let progress: Double?
    let unwatched: Bool
    let unwatchedCount: Int?
    let watched: Bool
    let downloaded: Bool
    let systemImage: String
    @Environment(\.metrics) private var metrics

    public init(imageURL: URL?, aspectRatio: CGFloat, maxPixelSize: Int, progress: Double? = nil, unwatched: Bool = false,
                unwatchedCount: Int? = nil, watched: Bool = false, downloaded: Bool = false, systemImage: String = "film") {
        self.downloaded = downloaded
        self.imageURL = imageURL
        self.aspectRatio = aspectRatio
        self.maxPixelSize = maxPixelSize
        self.progress = progress
        self.unwatched = unwatched
        self.unwatchedCount = unwatchedCount
        self.watched = watched
        self.systemImage = systemImage
    }

    public var body: some View {
        Color.clear
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay { RemoteImage(url: imageURL, maxPixelSize: metrics.pixels(maxPixelSize), systemImage: systemImage) }
            .overlay(alignment: .topTrailing) {
                if unwatched {
                    UnwatchedMark(count: unwatchedCount).padding(metrics.cardRadius * 0.6)
                } else if watched {
                    WatchedMark().padding(metrics.cardRadius)
                }
            }
            .overlay(alignment: .topLeading) {
                if downloaded { DownloadedMark().padding(metrics.cardRadius * 0.8) }
            }
            .overlay(alignment: .bottom) {
                if let progress { WatchProgressBar(progress) }
            }
            .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius))
    }
}

/// A poster with its title underneath: the unit of every grid and poster row.
public struct PosterCard: View {
    let title: String
    let caption: String?
    let imageURL: URL?
    let progress: Double?
    let unwatched: Bool
    let unwatchedCount: Int?
    let aspectRatio: CGFloat
    let maxPixelSize: Int
    let showsTitle: Bool
    let downloaded: Bool
    @Environment(\.metrics) private var metrics

    public init(title: String, caption: String?, imageURL: URL?, progress: Double? = nil, unwatched: Bool = false,
                unwatchedCount: Int? = nil, aspectRatio: CGFloat = Theme.posterAspectRatio, maxPixelSize: Int = 480,
                showsTitle: Bool = true, downloaded: Bool = false) {
        self.downloaded = downloaded
        self.title = title
        self.caption = caption
        self.imageURL = imageURL
        self.progress = progress
        self.unwatched = unwatched
        self.unwatchedCount = unwatchedCount
        self.aspectRatio = aspectRatio
        self.maxPixelSize = maxPixelSize
        self.showsTitle = showsTitle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: metrics.captionSize * 0.5) {
            CardArtwork(imageURL: imageURL, aspectRatio: aspectRatio, maxPixelSize: maxPixelSize, progress: progress,
                        unwatched: unwatched, unwatchedCount: unwatchedCount, downloaded: downloaded)
                .cardFocusTarget()
            if showsTitle {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: metrics.captionSize + 1, weight: .semibold)).foregroundStyle(Palette.text).lineLimit(1)
                    if let caption {
                        Text(caption).font(.system(size: metrics.captionSize)).foregroundStyle(Palette.textTertiary).lineLimit(1)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A 16:9 still with progress, title and caption: Continue Watching, episodes, extras.
public struct LandscapeCard: View {
    let title: String
    let caption: String?
    let imageURL: URL?
    let progress: Double?
    let watched: Bool
    let downloaded: Bool
    let maxPixelSize: Int
    @Environment(\.metrics) private var metrics

    public init(title: String, caption: String?, imageURL: URL?, progress: Double? = nil, watched: Bool = false,
                downloaded: Bool = false, maxPixelSize: Int = 640) {
        self.downloaded = downloaded
        self.title = title
        self.caption = caption
        self.imageURL = imageURL
        self.progress = progress
        self.watched = watched
        self.maxPixelSize = maxPixelSize
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: metrics.captionSize * 0.5) {
            CardArtwork(imageURL: imageURL, aspectRatio: Theme.landscapeAspectRatio, maxPixelSize: maxPixelSize,
                        progress: progress, watched: watched, downloaded: downloaded, systemImage: "play.rectangle")
                .cardFocusTarget()
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: metrics.captionSize + 1, weight: .semibold)).foregroundStyle(Palette.text).lineLimit(1)
                if let caption, !caption.isEmpty {
                    Text(caption).font(.system(size: metrics.captionSize)).foregroundStyle(Palette.textTertiary).lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A cast or crew member: round photo, name, role.
public struct PersonCard: View {
    let name: String
    let role: String?
    let imageURL: URL?
    @Environment(\.metrics) private var metrics

    public init(name: String, role: String?, imageURL: URL?) {
        self.name = name
        self.role = role
        self.imageURL = imageURL
    }

    public var body: some View {
        VStack(spacing: metrics.captionSize * 0.4) {
            Color.clear
                .frame(width: metrics.castImageSize, height: metrics.castImageSize)
                .overlay { RemoteImage(url: imageURL, maxPixelSize: Int(metrics.castImageSize * 2), systemImage: "person.fill") }
                .clipShape(Circle())
                .cardFocusTarget(shape: .circle)
            Text(name).font(.system(size: metrics.captionSize, weight: .semibold)).foregroundStyle(Palette.text).lineLimit(1)
            if let role, !role.isEmpty {
                Text(role).font(.system(size: metrics.captionSize - 1)).foregroundStyle(Palette.textTertiary).lineLimit(1)
            }
        }
        .frame(width: metrics.castImageSize * 1.25)
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
    }
}
