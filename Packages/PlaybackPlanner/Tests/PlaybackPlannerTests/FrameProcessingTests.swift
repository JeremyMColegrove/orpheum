import Foundation
import MediaCore
import Testing
@testable import PlaybackPlanner

/// Picture steps (`VideoPlan.processing`): native engine only, never at the cost of Dolby Vision,
/// every step left out noted, and never a reason to pick another engine.
@Suite struct FrameProcessingTests {
    static let wanted: [FrameProcessing] = [.upscale(toHeight: 2160), .sharpen(strength: 0.3)]
    static let preferences = PlaybackPreferences(frameProcessing: wanted)

    static func hdr10() -> MediaFacts {
        Make.facts("mkv", [Make.video("hevc", range: .hdr10, transfer: "smpte2084", frameRate: 23.976),
                           Make.audio("a", "eac3", channels: 6)])
    }

    @Test func nothingAskedNothingPlanned() {
        let plan = PlaybackPlanner.plan(Self.hdr10(), environment: Environments.target)
        #expect(plan.video?.processing == [])
        #expect(!plan.notes.contains { if case .frameProcessingSkipped = $0 { true } else { false } })
    }

    /// The reference setup, with every picture stage built.
    static let withStages: PlaybackEnvironment = {
        var environment = Environments.target
        environment.device.nativeFeatures.formUnion([.upscaling, .sharpening, .frameInterpolation])
        return environment
    }()

    @Test func theNativeEngineKeepsTheStepsInOrder() {
        let plan = PlaybackPlanner.plan(Self.hdr10(), environment: Self.withStages, preferences: Self.preferences)
        #expect(plan.engine == .native)
        #expect(plan.video?.processing == Self.wanted)
        #expect(!plan.notes.contains { if case .frameProcessingSkipped = $0 { true } else { false } })
    }

    @Test func onlyStagesInThisBuildArePlanned() {
        var environment = Self.withStages
        environment.device.nativeFeatures.remove(.sharpening)
        let plan = PlaybackPlanner.plan(Self.hdr10(), environment: environment, preferences: Self.preferences)
        #expect(plan.video?.processing == [.upscale(toHeight: 2160)])
        #expect(plan.notes.contains(.frameProcessingSkipped(.sharpen(strength: 0.3), .notBuilt)))
    }

    @Test func dolbyVisionIsNeverTradedForProcessing() throws {
        let plan = PlaybackPlanner.plan(try Make.canonical("detail-dv-p5-mkv"), environment: Self.withStages,
                                        preferences: Self.preferences)
        #expect(plan.video?.dolbyVision == .native(profile: 5))
        #expect(plan.video?.processing == [])
        #expect(plan.notes.contains(.frameProcessingSkipped(.upscale(toHeight: 2160), .keepsDolbyVision)))
        #expect(plan.notes.contains(.frameProcessingSkipped(.sharpen(strength: 0.3), .keepsDolbyVision)))
    }

    @Test func otherEnginesSkipWithANote() {
        let (steps, notes) = PlaybackPlanner.planProcessing(Self.wanted, engine: .mpv, dolbyVision: .none,
                                                            features: Set(NativeFeature.allCases))
        #expect(steps.isEmpty)
        #expect(notes == Self.wanted.map { .frameProcessingSkipped($0, .engineCannotProcess) })
    }

    @Test func processingNeverChangesTheEngineOrTheRestOfThePlan() throws {
        for (_, facts) in try Files.all() {
            for (_, environment) in Environments.all {
                let plain = PlaybackPlanner.plan(facts, environment: environment)
                var processed = PlaybackPlanner.plan(facts, environment: environment, preferences: Self.preferences)
                #expect(processed.engine == plain.engine)
                processed.video?.processing = []
                processed.notes.removeAll { if case .frameProcessingSkipped = $0 { true } else { false } }
                #expect(processed == plain)
            }
        }
    }

    @Test func emptyProcessingIsLeftOutOfTheJSON() throws {
        let plain = VideoPlan(streamID: "v", output: .hdr10)
        let json = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        #expect(!json.contains("processing"))
        let processed = VideoPlan(streamID: "v", output: .hdr10, processing: Self.wanted)
        #expect(try JSONDecoder().decode(VideoPlan.self, from: JSONEncoder().encode(processed)) == processed)
        #expect(try JSONDecoder().decode(VideoPlan.self, from: JSONEncoder().encode(plain)) == plain)
    }
}
