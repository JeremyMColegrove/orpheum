import CoreImage
import DesignSystem
import SwiftUI

/// Behind Now Playing: the cover's own colours, blurred far past recognition, vivid under a light
/// veil, drifting and breathing very slowly (subtle, tasteful; still with
/// Reduce Motion). A new album crossfades in.
///
/// The blur is made once per cover, into a small bitmap (`BlurredArtwork`), and drawn large: each
/// frame only moves a picture, which costs the Apple TV nothing.
struct NowPlayingBackdrop: View {
    let url: URL?
    @State private var blurred: BlurredArtwork.Result?
    @State private var blurredURL: URL?
    /// Increase Contrast: a darker veil still.
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The cover's size as loaded for blurring: small, since only its colours survive.
    static let sourcePixels = 300

    var body: some View {
        // Takes exactly the space it's given: the picture fills it and is cropped. (A fill-scaled
        // image as a plain ZStack child sizes the stack by its own shape, and with it the whole
        // screen, pushing the top and bottom off the display.)
        Palette.background
            .overlay {
                if let image = current?.image {
                    // 30 frames a second is plenty for movement this slow.
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                            .modifier(Drift(t: reduceMotion ? 0 : t))
                    }
                    .id(blurredURL ?? url)
                    .transition(.opacity)
                }
            }
            .overlay { veil }
            .clipped()
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .task(id: url) { blurred = await BlurredArtwork.load(url); blurredURL = url }
        .animation(.easeInOut(duration: 1.2), value: blurredURL)
    }

    /// Made for this URL already (a cover seen before shows in the first frame).
    private var current: BlurredArtwork.Result? {
        if let blurred, blurredURL == url { return blurred }
        return url.flatMap(BlurredArtwork.cached) ?? blurred
    }

    /// A slow wander, a few percent of the screen each way, and a gentle breath in scale, on
    /// periods that never line up (about 40 to 60 s), so it never visibly repeats. Scaled up enough
    /// that the picture's edges never show.
    private struct Drift: ViewModifier {
        let t: TimeInterval

        func body(content: Content) -> some View {
            content
                .scaleEffect(1.22 + 0.05 * sin(t * 2 * .pi / 47))
                .visualEffect { view, proxy in
                    view.offset(x: proxy.size.width * 0.04 * sin(t * 2 * .pi / 41),
                                y: proxy.size.height * 0.04 * cos(t * 2 * .pi / 59))
                }
        }
    }

    /// Darkens the colours well below white text on any cover, more at the edges.
    private var veil: some View {
        let increased = contrast == .increased
        return ZStack {
            Palette.background.opacity(increased ? 0.6 : 0.34)
            RadialGradient(colors: [Palette.background.opacity(0), Palette.background.opacity(increased ? 0.75 : 0.5)],
                           center: .center, startRadius: 0, endRadius: 1400)
        }
    }
}

/// A cover blurred into a small, saturated bitmap of its colours (for drawing large), and its
/// colour brightened into a tint for text. Kept by URL (a few dozen: a party's worth of albums)
/// so a cover comes back instantly.
enum BlurredArtwork {
    struct Result: @unchecked Sendable {
        let image: CGImage
        /// The cover's average colour made bright enough to read on the dark backdrop; nil for a
        /// cover with too little colour (grey, black and white), which keeps the usual grey.
        let tint: Color?
    }

    /// The blur's longer side, in pixels: soft enough to scale up across a 4K screen smoothly.
    static let pixels: CGFloat = 96

    private final class Box {
        let result: Result
        init(_ result: Result) { self.result = result }
    }

    // CIContext and NSCache are thread-safe.
    private static let context = CIContext(options: [.cacheIntermediates: false])
    nonisolated(unsafe) private static let cache: NSCache<NSURL, Box> = {
        let cache = NSCache<NSURL, Box>()
        cache.countLimit = 48
        return cache
    }()

    static func cached(_ url: URL) -> Result? {
        cache.object(forKey: url as NSURL)?.result
    }

    /// The cover at `url` (cached, or loaded and made off the main thread).
    static func load(_ url: URL?) async -> Result? {
        guard let url else { return nil }
        if let cached = cached(url) { return cached }
        guard let source = await ImagePipeline.shared.image(for: url, maxPixelSize: NowPlayingBackdrop.sourcePixels),
              !Task.isCancelled else { return nil }
        let made = await Task.detached(priority: .userInitiated) { make(source) }.value
        if let made { cache.setObject(Box(made), forKey: url as NSURL) }
        return made
    }

    private static func make(_ image: CGImage) -> Result? {
        let input = CIImage(cgImage: image)
        let longest = max(input.extent.width, input.extent.height)
        guard longest > 0 else { return nil }
        let scale = pixels / longest
        let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = small.extent.integral
        let blurred = small.clampedToExtent()
            .applyingGaussianBlur(sigma: 7)
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1.6,
                kCIInputBrightnessKey: -0.04,
            ])
            .cropped(to: extent)
        guard let output = context.createCGImage(blurred, from: extent) else { return nil }
        return Result(image: output, tint: tint(of: small, extent: extent))
    }

    /// The average colour, at full brightness and a little more saturated.
    private static func tint(of image: CIImage, extent: CGRect) -> Color? {
        let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: extent)])
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let (r, g, b) = (Double(pixel[0]) / 255, Double(pixel[1]) / 255, Double(pixel[2]) / 255)
        let high = max(r, g, b), low = min(r, g, b)
        guard high > 0.02, (high - low) / high > 0.12 else { return nil }
        // Hue kept; saturation lifted (capped so it doesn't turn neon) and brightness to near full.
        let saturation = min(0.75, (high - low) / high * 1.25)
        let brightness = 0.95
        func channel(_ value: Double) -> Double {
            let fraction = (value - low) / (high - low)
            return brightness * (1 - saturation * (1 - fraction))
        }
        return Palette.color(red: channel(r), green: channel(g), blue: channel(b))
    }
}

/// Three bars dancing while music plays (still with Reduce Motion), low and still when paused.
struct EqualizerBars: View {
    let playing: Bool
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: !playing || reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            GeometryReader { proxy in
                let gap = proxy.size.width * 0.2
                let width = (proxy.size.width - gap * 2) / 3
                HStack(alignment: .bottom, spacing: gap) {
                    ForEach(0..<3, id: \.self) { bar in
                        Capsule()
                            .fill(color)
                            .frame(width: width, height: max(width, proxy.size.height * level(bar, t)))
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottom)
            }
        }
        .accessibilityHidden(true)
    }

    private func level(_ bar: Int, _ t: TimeInterval) -> CGFloat {
        guard playing else { return 0.3 }
        guard !reduceMotion else { return [0.5, 0.9, 0.65][bar] }
        let speed = [5.3, 7.1, 6.2][bar]
        let phase = [0, 1.7, 3.1][bar]
        let wave = abs(sin(t * speed + phase)) * 0.6 + abs(sin(t * speed * 0.37 + phase)) * 0.4
        return 0.22 + 0.78 * wave
    }
}
