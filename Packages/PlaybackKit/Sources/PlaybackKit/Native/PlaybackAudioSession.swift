import AVFoundation
import MediaCore
import os

/// The app's audio session for video playback (iOS and tvOS; macOS has none). Long-form video
/// routing, multichannel content allowed, and as many output channels as the route has, so decoded
/// 5.1/7.1 PCM reaches a receiver as such instead of being mixed down to stereo. Failures are logged:
/// playback still works, possibly in stereo.
enum PlaybackAudioSession {
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit.AudioSession")

    /// Off the main thread: `setActive` and the channel request wait on the audio server (and on
    /// tvOS the HDMI route), which froze the player's fade-in when run on the main thread.
    static func activate() async {
        #if os(iOS) || os(tvOS)
        await Task.detached(priority: .userInitiated) { configure() }.value
        #endif
    }

    /// For music: long-form audio routing (AirPlay, the system's audio route picker), playing
    /// on in the background (`UIBackgroundModes` audio), multichannel kept as for video.
    static func activateForMusic() async {
        #if os(iOS) || os(tvOS)
        await Task.detached(priority: .userInitiated) { configure(music: true) }.value
        #endif
    }

    #if os(iOS) || os(tvOS)
    /// Also done at launch (`PlaybackWarmUp`); setting it again is cheap.
    static func setCategory() {
        do {
            try applyCategory(AVAudioSession.sharedInstance())
        } catch {
            logger.error("Audio session category failed: \(String(describing: error), privacy: .public)")
        }
    }

    private static func applyCategory(_ session: AVAudioSession, music: Bool = false) throws {
        if music {
            #if os(iOS)
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
            #else
            try session.setCategory(.playback, mode: .default)
            #endif
            return
        }
        #if os(iOS)
        try session.setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo)
        #else
        // tvOS has no route-sharing choice: it is a long-form video device already.
        try session.setCategory(.playback, mode: .moviePlayback)
        #endif
    }

    private static func configure(music: Bool = false) {
        let session = AVAudioSession.sharedInstance()
        do {
            try applyCategory(session, music: music)
            try session.setActive(true)
            try session.setSupportsMultichannelContent(true)
            let channels = min(session.maximumOutputNumberOfChannels, 8)
            if channels > 1 { try session.setPreferredOutputNumberOfChannels(channels) }
        } catch {
            logger.error("Audio session setup failed: \(String(describing: error), privacy: .public)")
        }
    }
    #endif
}
