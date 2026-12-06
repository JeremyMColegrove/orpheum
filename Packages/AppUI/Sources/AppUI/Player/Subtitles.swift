import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// The player's subtitles, text or pictures. Its own view, reading the model itself: subtitles
/// change with every cue (and libass pictures up to 20 times a second), and only this layer may
/// be redrawn for that, not the player screen with its controls.
struct PlayerSubtitles: View {
    let model: PlayerModel
    let controlsVisible: Bool
    @Environment(\.metrics) private var metrics

    var body: some View {
        #if os(tvOS) || os(iOS)
        // Drawn on layers, never as views coming and going (`SubtitleLayers`).
        SubtitleLayers(content: SubtitleLayerView.Content(
            text: model.subtitleText, pictures: model.subtitlePictures, style: model.subtitleStyle,
            aspectRatio: model.videoAspectRatio, controlsVisible: controlsVisible,
            lift: metrics.layout == .tv ? 300 : 130), onCanvas: model.setSubtitleCanvas)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        #else
        views
        #endif
    }

    @ViewBuilder
    private var views: some View {
        // Always there, even with nothing showing: it reports the canvas size, so the first
        // ASS line and the one after a resize are drawn at the right size.
        SubtitleImagesOverlay(images: model.subtitlePictures, aspectRatio: model.videoAspectRatio, onCanvas: model.setSubtitleCanvas)
            .ignoresSafeArea()
            .allowsHitTesting(false)
        if let text = model.subtitleText {
            SubtitleOverlay(text: text, style: model.subtitleStyle, aspectRatio: model.videoAspectRatio,
                            controlsVisible: controlsVisible)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
    }
}

/// Text subtitles in the user's style, sized to the picture (not the window) and kept near its
/// bottom edge, above the controls while they show.
struct SubtitleOverlay: View {
    let text: AttributedString
    let style: SubtitleStyle
    let aspectRatio: Double?
    let controlsVisible: Bool
    @Environment(\.metrics) private var metrics

    var body: some View {
        GeometryReader { geometry in
            let video = SubtitleImagesOverlay.videoRect(in: geometry.size, aspectRatio: aspectRatio)
            let margin = max(video.height * 0.06, geometry.size.height - video.maxY + 24)
            VStack {
                Spacer()
                StyledSubtitleText(text: text, style: style, videoHeight: video.height)
                    .frame(maxWidth: video.width * 0.9)
                    .padding(.bottom, controlsVisible ? max(margin, metrics.layout == .tv ? 300 : 130) : margin)
                    .animation(.easeOut(duration: 0.2), value: controlsVisible)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

/// One subtitle in a `SubtitleStyle`: letter height a share of the picture's height, the chosen
/// colour, edge and background box. Also the Settings preview.
struct StyledSubtitleText: View {
    let text: AttributedString
    let style: SubtitleStyle
    let videoHeight: CGFloat

    var body: some View {
        let size = max(12, videoHeight * style.size.heightFraction)
        let rgb = style.color.rgb
        let font = Font.system(size: size, weight: .medium)
        Text(text)
            .font(font)
            .foregroundStyle(Palette.color(red: rgb.red, green: rgb.green, blue: rgb.blue))
            .multilineTextAlignment(.center)
            .modifier(SubtitleEdge(edge: style.edge, size: size, text: text, font: font))
            .padding(.horizontal, style.background == .none ? 0 : size * 0.35)
            .padding(.vertical, style.background == .none ? 0 : size * 0.12)
            .background(Palette.videoBackground.opacity(style.background.opacity), in: RoundedRectangle(cornerRadius: size * 0.15))
            .accessibilityLabel(String(text.characters))
    }
}

private struct SubtitleEdge: ViewModifier {
    let edge: SubtitleStyle.Edge
    let size: CGFloat
    let text: AttributedString
    let font: Font

    /// The outline's eight directions (a ring of copies around the letters).
    private static let directions: [(x: CGFloat, y: CGFloat)] = [
        (1, 0), (-1, 0), (0, 1), (0, -1), (0.7, 0.7), (-0.7, 0.7), (0.7, -0.7), (-0.7, -0.7),
    ]

    func body(content: Content) -> some View {
        switch edge {
        case .outline:
            // The text drawn in black eight times around itself, under the real text. Not
            // `.shadow`: each shadow is an offscreen pass over the whole picture on every frame
            // a subtitle shows (the trace on Apple TV 4K counted up to 23 a frame).
            let width = max(1, size * 0.05)
            let plain = Self.withoutColors(text)
            content.background {
                ZStack {
                    ForEach(Self.directions.indices, id: \.self) { index in
                        let direction = Self.directions[index]
                        Text(plain)
                            .font(font)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(Palette.videoBackground)
                            .offset(x: direction.x * width, y: direction.y * width)
                    }
                }
            }
        case .dropShadow:
            content
                .shadow(color: Palette.videoBackground, radius: 2)
                .shadow(color: Palette.videoBackground.opacity(0.8), radius: size * 0.15)
        case .none:
            content
        }
    }

    /// The outline is black even where the subtitle file colours its words.
    private static func withoutColors(_ text: AttributedString) -> AttributedString {
        var plain = text
        plain[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = nil
        return plain
    }
}

/// PGS/VobSub pictures, placed on the subtitle canvas, which covers the video picture (aspect-fit
/// in the view, as the video layer is).
struct SubtitleImagesOverlay: View {
    let images: [SubtitlePicture]
    let aspectRatio: Double?
    /// The picture's size in pixels, for subtitles drawn at screen resolution (ASS).
    let onCanvas: (CGSize) -> Void
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geometry in
            let video = Self.videoRect(in: geometry.size, aspectRatio: aspectRatio)
            let pixels = CGSize(width: (video.width * displayScale).rounded(), height: (video.height * displayScale).rounded())
            Color.clear
                .onChange(of: pixels, initial: true) { _, size in onCanvas(size) }
            ForEach(images.indices, id: \.self) { index in
                let image = images[index]
                Image(decorative: image.image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: image.frame.width * video.width, height: image.frame.height * video.height)
                    .position(x: video.minX + image.frame.midX * video.width, y: video.minY + image.frame.midY * video.height)
            }
        }
        .accessibilityHidden(true)
    }

    static func videoRect(in size: CGSize, aspectRatio: Double?) -> CGRect {
        guard let aspectRatio, aspectRatio > 0, size.width > 0, size.height > 0 else { return CGRect(origin: .zero, size: size) }
        if size.width / size.height > aspectRatio {
            let width = size.height * aspectRatio
            return CGRect(x: (size.width - width) / 2, y: 0, width: width, height: size.height)
        }
        let height = size.width / aspectRatio
        return CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height)
    }
}


#if os(tvOS) || os(iOS)
/// Apple TV, iPhone, iPad: subtitles drawn on layers of one view that never changes. A line
/// appearing or going as views made the focus system look again across the whole window, and an
/// open menu (Subtitles, Audio) lost and found its focus with every line: it flickered 2 or 3
/// times, then held until the next line. Layers change their pictures without the
/// view tree, focus or accessibility hearing of it.
struct SubtitleLayers: UIViewRepresentable {
    let content: SubtitleLayerView.Content
    let onCanvas: (CGSize) -> Void

    func makeUIView(context: Context) -> SubtitleLayerView { SubtitleLayerView() }

    func updateUIView(_ view: SubtitleLayerView, context: Context) {
        view.onCanvas = onCanvas
        view.content = content
    }
}

final class SubtitleLayerView: UIView {
    struct Content: Equatable {
        var text: AttributedString?
        var pictures: [SubtitlePicture] = []
        var style: SubtitleStyle = .standard
        var aspectRatio: Double?
        var controlsVisible = false
        /// How high the text sits while the controls show.
        var lift: CGFloat = 0
    }

    var content = Content() {
        didSet { if content != oldValue { setNeedsLayout() } }
    }
    var onCanvas: (CGSize) -> Void = { _ in }

    private let textLayer = CALayer()
    private var pictureLayers: [CALayer] = []
    /// The text drawn last, kept while it's the same line in the same style and size.
    private var drawn: (text: AttributedString, style: SubtitleStyle, videoSize: CGSize, image: CGImage, pad: CGFloat)?
    private var reportedCanvas: CGSize?
    private var controlsWereVisible = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        textLayer.contentsGravity = .resize
        layer.addSublayer(textLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = traitCollection.displayScale
        let video = SubtitleImagesOverlay.videoRect(in: bounds.size, aspectRatio: content.aspectRatio)
        let canvas = CGSize(width: (video.width * scale).rounded(), height: (video.height * scale).rounded())
        if canvas != reportedCanvas, canvas.width > 0 {
            reportedCanvas = canvas
            onCanvas(canvas)
        }

        // Only the lift with the controls moves smoothly; everything else changes at once.
        let lifting = content.controlsVisible != controlsWereVisible
        controlsWereVisible = content.controlsVisible
        CATransaction.begin()
        CATransaction.setDisableActions(!lifting)
        if lifting {
            CATransaction.setAnimationDuration(0.2)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        }
        placePictures(in: video, scale: scale)
        placeText(in: video, scale: scale)
        CATransaction.commit()
    }

    private func placePictures(in video: CGRect, scale: CGFloat) {
        let pictures = content.pictures
        while pictureLayers.count < pictures.count {
            let picture = CALayer()
            picture.contentsGravity = .resize
            picture.magnificationFilter = .linear
            picture.minificationFilter = .trilinear
            layer.insertSublayer(picture, below: textLayer)
            pictureLayers.append(picture)
        }
        for (index, picture) in pictureLayers.enumerated() {
            guard index < pictures.count else {
                picture.isHidden = true
                picture.contents = nil
                continue
            }
            let image = pictures[index]
            picture.isHidden = false
            picture.contents = image.image
            picture.frame = CGRect(x: video.minX + image.frame.minX * video.width, y: video.minY + image.frame.minY * video.height,
                                   width: image.frame.width * video.width, height: image.frame.height * video.height)
        }
    }

    private func placeText(in video: CGRect, scale: CGFloat) {
        guard let text = content.text, video.height > 0 else {
            textLayer.isHidden = true
            return
        }
        if drawn?.text != text || drawn?.style != content.style || drawn?.videoSize != video.size {
            drawn = render(text, videoSize: video.size, scale: scale)
        }
        guard let drawn else { return textLayer.isHidden = true }
        let size = CGSize(width: CGFloat(drawn.image.width) / scale, height: CGFloat(drawn.image.height) / scale)
        // As `SubtitleOverlay`: near the picture's bottom edge, above the controls while they show.
        let margin = max(video.height * 0.06, bounds.height - video.maxY + 24)
        let bottom = bounds.height - (content.controlsVisible ? max(margin, content.lift) : margin)
        textLayer.contents = drawn.image
        textLayer.contentsScale = scale
        textLayer.isHidden = false
        textLayer.frame = CGRect(x: video.midX - size.width / 2, y: bottom + drawn.pad - size.height,
                                 width: size.width, height: size.height)
    }

    /// The line in the user's style (`StyledSubtitleText`, as everywhere else), as a picture with
    /// room around it for the outline or shadow.
    private func render(_ text: AttributedString, videoSize: CGSize, scale: CGFloat)
        -> (text: AttributedString, style: SubtitleStyle, videoSize: CGSize, image: CGImage, pad: CGFloat)? {
        let pad = max(12, videoSize.height * content.style.size.heightFraction * 0.4)
        let renderer = ImageRenderer(content: StyledSubtitleText(text: text, style: content.style, videoHeight: videoSize.height)
            .frame(maxWidth: videoSize.width * 0.9)
            .fixedSize(horizontal: false, vertical: true)
            .padding(pad))
        renderer.proposedSize = ProposedViewSize(width: videoSize.width * 0.9 + pad * 2, height: nil)
        renderer.scale = scale
        guard let image = renderer.cgImage else { return nil }
        return (text, content.style, videoSize, image, pad)
    }
}
#endif
