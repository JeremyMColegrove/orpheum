import DesignSystem
import SwiftUI

/// Now Playing's record style: a black record with the song's cover as its round label, turning
/// slowly while the music plays and stopping where it is when paused (still with Reduce Motion).
/// The grooves and the light across them stay put, as they would under a real lamp; only the
/// label shows the turn. A tonearm pivots at the top right corner: it swings in to rest its
/// stylus on the grooves while the music plays and back out to its rest when paused. Fills the
/// square it's given, the record dead centre (off centre bothered the eye), a
/// little smaller than the square so the arm's corner and its rest clear the edge.
struct RecordDisc: View {
    let url: URL?
    let maxPixelSize: Int
    let turning: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Where the label had turned to when it last stopped (degrees).
    @State private var settled: Double = 0
    /// When it last started turning; nil while still.
    @State private var since: Date?

    /// One turn every 24 seconds: slow, a mood rather than a turntable's 33⅓.
    static let degreesPerSecond: Double = 360 / 24
    /// The label's diameter, as a share of the record's (bigger than a real label, for the art).
    static let labelShare: CGFloat = 0.44
    /// The record's diameter and centre, as shares of the square; the arm's pivot likewise.
    static let discShare: CGFloat = 0.84
    static let discCenter = CGPoint(x: 0.5, y: 0.5)
    static let pivot = CGPoint(x: 0.92, y: 0.1)
    /// Where the stylus sits while playing: this far out from the record's centre (a share of the
    /// square), a little below its right-hand side. The arm turns about 16° in to reach it.
    static let stylusRadius: CGFloat = 0.29
    static let stylusAngle: Angle = .degrees(15)
    /// The arm at rest, turned this far outward from straight down, clear of the centred record.
    static let restAngle: Angle = .degrees(-5)

    private var spinning: Bool { turning && !reduceMotion }

    var body: some View {
        GeometryReader { proxy in
            let square = min(proxy.size.width, proxy.size.height)
            let side = square * Self.discShare
            ZStack {
                ZStack {
                    vinyl(side: side)
                    RecordGrooves(labelShare: Self.labelShare)
                    sheen
                    TimelineView(.animation(paused: !spinning)) { context in
                        label(side: side)
                            .rotationEffect(.degrees(angle(at: context.date)))
                    }
                    spindle(side: side)
                }
                .frame(width: side, height: side)
                .position(x: square * Self.discCenter.x, y: square * Self.discCenter.y)
                Tonearm(square: square, playing: turning)
            }
            .frame(width: square, height: square)
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
        .onChange(of: spinning, initial: true) { _, on in
            let now = Date()
            if on {
                since = now
            } else {
                settled = angle(at: now).truncatingRemainder(dividingBy: 360)
                since = nil
            }
        }
        .accessibilityHidden(true)
    }

    private func angle(at date: Date) -> Double {
        // Clamped: the first frame after starting can carry a date from before it.
        settled + max(0, since.map { date.timeIntervalSince($0) } ?? 0) * Self.degreesPerSecond
    }

    /// Near-black, a touch lighter towards the middle.
    private func vinyl(side: CGFloat) -> some View {
        Circle()
            .fill(RadialGradient(colors: [Palette.grey(0.12), Palette.grey(0.05), Palette.grey(0.03)],
                                 center: .center, startRadius: 0, endRadius: side / 2))
            .overlay { Circle().strokeBorder(Color.white.opacity(0.09), lineWidth: 1) }
    }

    /// Two soft streaks of light on opposite sides, as a lamp catches the grooves.
    private var sheen: some View {
        Circle()
            .fill(AngularGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .white.opacity(0.11), location: 0.08),
                .init(color: .clear, location: 0.2),
                .init(color: .clear, location: 0.5),
                .init(color: .white.opacity(0.07), location: 0.58),
                .init(color: .clear, location: 0.7),
                .init(color: .clear, location: 1),
            ], center: .center, angle: .degrees(-70)))
            .blendMode(.plusLighter)
            .allowsHitTesting(false)
    }

    private func label(side: CGFloat) -> some View {
        let diameter = side * Self.labelShare
        return RemoteImage(url: url, maxPixelSize: maxPixelSize, systemImage: "music.note")
            .frame(width: diameter, height: diameter)
            .clipShape(Circle())
            .overlay { Circle().strokeBorder(Color.black.opacity(0.4), lineWidth: max(1, side * 0.004)) }
    }

    /// The hole in the middle, with the spindle's rim catching the light.
    private func spindle(side: CGFloat) -> some View {
        let diameter = max(6, side * 0.03)
        return Circle()
            .fill(RadialGradient(colors: [Palette.grey(0.75), Palette.grey(0.35)],
                                 center: .topLeading, startRadius: 0, endRadius: diameter))
            .frame(width: diameter, height: diameter)
            .overlay { Circle().strokeBorder(Color.black.opacity(0.5), lineWidth: 1) }
            .shadow(color: .black.opacity(0.5), radius: 1.5, y: 1)
    }
}

/// The arm, drawn pointing straight down from its pivot and turned about it: a counterweight
/// behind the pivot, a silver tube, and a headshell at the end. The pivot's base doesn't turn.
private struct Tonearm: View {
    let square: CGFloat
    let playing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// From the pivot to the stylus.
    private var length: CGFloat {
        let tip = stylus
        return hypot(tip.x - pivot.x, tip.y - pivot.y)
    }

    private var pivot: CGPoint { CGPoint(x: square * RecordDisc.pivot.x, y: square * RecordDisc.pivot.y) }

    private var stylus: CGPoint {
        let center = CGPoint(x: square * RecordDisc.discCenter.x, y: square * RecordDisc.discCenter.y)
        let radius = square * RecordDisc.stylusRadius
        let angle = RecordDisc.stylusAngle.radians
        return CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
    }

    /// Turned clockwise from straight down: onto the record to play, a touch outward at rest
    /// (`RecordDisc.restAngle`, so the arm hangs clear of the record's edge).
    private var angle: Angle {
        guard playing else { return RecordDisc.restAngle }
        return .radians(atan2(pivot.x - stylus.x, stylus.y - pivot.y))
    }

    private var metal: LinearGradient {
        LinearGradient(colors: [Palette.grey(0.5), Palette.grey(0.93), Palette.grey(0.62)],
                       startPoint: .leading, endPoint: .trailing)
    }

    var body: some View {
        let unit = square
        let reach = length
        // Twice the reach tall, so the pivot is the view's centre and it turns about it.
        let height = (reach + unit * 0.06) * 2
        let headHeight = unit * 0.075
        ZStack {
            ZStack {
                // Counterweight, behind the pivot.
                RoundedRectangle(cornerRadius: unit * 0.008, style: .continuous)
                    .fill(LinearGradient(colors: [Palette.grey(0.22), Palette.grey(0.42), Palette.grey(0.2)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: unit * 0.05, height: unit * 0.06)
                    .position(x: unit * 0.06, y: height / 2 - unit * 0.07)
                // Tube.
                Capsule()
                    .fill(metal)
                    .frame(width: max(2, unit * 0.013), height: reach - headHeight * 0.6 + unit * 0.04)
                    .position(x: unit * 0.06, y: height / 2 + (reach - headHeight * 0.6 - unit * 0.04) / 2)
                // Headshell, angled a little, the stylus at its foot.
                RoundedRectangle(cornerRadius: unit * 0.006, style: .continuous)
                    .fill(LinearGradient(colors: [Palette.grey(0.16), Palette.grey(0.32)],
                                         startPoint: .leading, endPoint: .trailing))
                    .overlay {
                        RoundedRectangle(cornerRadius: unit * 0.006, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.25), lineWidth: 1)
                    }
                    .frame(width: unit * 0.034, height: headHeight)
                    .rotationEffect(.degrees(-14), anchor: .top)
                    .position(x: unit * 0.06, y: height / 2 + reach - headHeight / 2)
            }
            .frame(width: unit * 0.12, height: height)
            .shadow(color: .black.opacity(0.55), radius: unit * 0.012, x: unit * 0.006, y: unit * 0.012)
            .rotationEffect(angle)
            .position(pivot)
            .animation(reduceMotion ? .easeInOut(duration: 0.4) : .spring(duration: 1.4, bounce: 0), value: playing)

            // The pivot's base.
            Circle()
                .fill(RadialGradient(colors: [Palette.grey(0.3), Palette.grey(0.12)],
                                     center: .topLeading, startRadius: 0, endRadius: unit * 0.1))
                .overlay { Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 1) }
                .overlay {
                    Circle().fill(metal).frame(width: unit * 0.045, height: unit * 0.045)
                }
                .frame(width: unit * 0.1, height: unit * 0.1)
                .shadow(color: .black.opacity(0.5), radius: unit * 0.01, y: unit * 0.008)
                .position(pivot)
        }
        .allowsHitTesting(false)
    }
}

/// A still record, for showing behind a sleeve (the neighbouring covers in the record style):
/// the vinyl and its grooves, a plain label. Fills the square it's given.
struct SleeveRecord: View {
    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [Palette.grey(0.12), Palette.grey(0.05), Palette.grey(0.03)],
                                     center: .center, startRadius: 0, endRadius: 200))
                .overlay { Circle().strokeBorder(Color.white.opacity(0.1), lineWidth: 1) }
            RecordGrooves(labelShare: RecordDisc.labelShare)
            Circle()
                .fill(Palette.grey(0.2))
                .scaleEffect(RecordDisc.labelShare)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

/// The record's grooves: fine rings from the label out to the edge, their shine varying a little,
/// with the darker smooth bands between tracks. Drawn once for a size; it never turns (rings look
/// the same at any angle).
private struct RecordGrooves: View {
    let labelShare: CGFloat

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let outer = min(size.width, size.height) / 2
            // A smooth run-out ring around the label, and a smooth lead-in at the edge.
            let inner = outer * (labelShare + 0.05)
            let lead = outer * 0.965
            let step = max(1.2, outer / 160)
            func ring(_ radius: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            }
            var radius = inner
            var index = 0.0
            while radius < lead {
                let shine = 0.03 + 0.035 * (0.5 + 0.5 * sin(index * 1.7) * cos(index * 0.31))
                context.stroke(ring(radius), with: .color(.white.opacity(shine)), lineWidth: step * 0.45)
                radius += step
                index += 1
            }
            for share in [0.58, 0.71, 0.84] {
                context.stroke(ring(outer * share), with: .color(.black.opacity(0.55)), lineWidth: step * 2.5)
            }
        }
        .allowsHitTesting(false)
    }
}
