import AppCore
import DesignSystem
import SwiftUI

/// The launch logo, shown while the cache loads and servers connect (about 2 s), and again over a
/// switch between Watch and Listen.
///
/// The mark fades in at the end of the name, then travels left into place, uncovering the name and
/// the mode it's opening (under it) as it goes; the words never move. Switching, it shows the mode being left, then rolls over to the new
/// one. Reduce Motion: everything shows at once.
///
/// The animation runs on time since it started, not on view state: at launch the root shows one
/// copy and the signed-in root replaces it with another a moment later, and the second carries on
/// from where the first had got to.
struct LaunchLogoView: View {
    /// When the launch logo first appeared; every launch copy animates from here.
    @MainActor private static var launchStart: Date?

    private static let markFade: TimeInterval = 0.45
    private static let slideDelay: TimeInterval = 0.35
    private static let slideDuration: TimeInterval = 0.85

    /// Fixed when the view appears: while a switch's cover fades out the library's mode has
    /// already changed, and the label mustn't change with it.
    @State private var target: AppMode
    /// The mode on show: `from` first when switching, then `target`.
    @State private var shown: AppMode
    @State private var start: Date
    @State private var finished = false
    private let isSwitch: Bool
    @Environment(\.metrics) private var metrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// - Parameters:
    ///   - mode: the mode being opened.
    ///   - from: switching: the mode being left. The logo then animates in again, from now.
    init(mode: AppMode, from: AppMode? = nil) {
        _target = State(initialValue: mode)
        _shown = State(initialValue: from ?? mode)
        isSwitch = from != nil
        if from == nil {
            let launchStart = Self.launchStart ?? .now
            Self.launchStart = launchStart
            _start = State(initialValue: launchStart)
        } else {
            _start = State(initialValue: .now)
        }
    }

    private var markSize: CGFloat {
        metrics.isTV ? 160 : metrics.layout == .regular ? 96 : 84
    }

    var body: some View {
        TimelineView(.animation(paused: reduceMotion || finished)) { context in
            let elapsed = reduceMotion || finished ? .infinity : context.date.timeIntervalSince(start)
            lockup(elapsed: elapsed)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { PosterWallBackground() }
        .task {
            let remaining = Self.slideDelay + Self.slideDuration - Date.now.timeIntervalSince(start)
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            finished = true
        }
        .task {
            guard shown != target else { return }
            // The name slides out with the mode being left, which shows a moment, then rolls over.
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 150 : 850))
            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.5, bounce: 0.15)) {
                shown = target
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isSwitch ? "Switching to \(target.title)" : "Orpheum is starting \(target.title)")
    }

    private func lockup(elapsed: TimeInterval) -> some View {
        let markIn = Self.easeOut(elapsed / Self.markFade)
        let travel = Self.easeInOut((elapsed - Self.slideDelay) / Self.slideDuration)
        return VStack(alignment: .leading, spacing: markSize * 0.03) {
            Text("Orpheum")
                .font(.system(size: markSize * 0.36, weight: .heavy))
                .tracking(-markSize * 0.008)
                .foregroundStyle(Palette.text)
            ZStack(alignment: .leading) {
                Text(shown.title.uppercased())
                    .font(.system(size: markSize * 0.14, weight: .bold))
                    .tracking(markSize * 0.05)
                    .foregroundStyle(Palette.accent)
                    .id(shown)
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .offset(y: markSize * 0.2).combined(with: .opacity),
                        removal: .offset(y: -markSize * 0.2).combined(with: .opacity)))
            }
            .clipped()
        }
        .fixedSize()
        .padding(.leading, markSize * 0.2)
        .frame(minHeight: markSize)
        // The words stay put and show only right of the mark's trailing edge, which starts at their
        // end and travels left with the mark: the mark uncovers them as it goes.
        .mask {
            GeometryReader { geometry in
                Rectangle()
                    .frame(width: geometry.size.width * travel)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .overlay(alignment: .leading) {
            GeometryReader { geometry in
                LogoMark(size: markSize)
                    .scaleEffect(0.9 + 0.1 * markIn)
                    .opacity(markIn)
                    .offset(x: -markSize + geometry.size.width * (1 - travel),
                            y: (geometry.size.height - markSize) / 2)
            }
        }
        // Room for the mark where it ends up, so the finished lockup is centred.
        .padding(.leading, markSize)
    }

    /// 0…1, ease-in-out cubic; clamped.
    private static func easeInOut(_ t: Double) -> CGFloat {
        let t = min(max(t, 0), 1)
        return CGFloat(t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2)
    }

    /// 0…1, ease-out cubic; clamped.
    private static func easeOut(_ t: Double) -> CGFloat {
        let t = min(max(t, 0), 1)
        return CGFloat(1 - pow(1 - t, 3))
    }
}
