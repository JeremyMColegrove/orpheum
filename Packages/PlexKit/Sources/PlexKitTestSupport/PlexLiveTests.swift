import Foundation

/// Whether tests may use the real Plex account. Off unless asked for: being signed in to the Debug
/// Mac app is not a request to test against the real server, so a plain test run stays offline
/// and repeatable, and the same checks run against `FakePlexServer` instead.
public enum PlexLiveTests {
    /// Each of these set to `1` asks for live tests. `PLEX_TEST_LIVE` asks for the read-only ones;
    /// the others already meant a live run (streaming, conversions, writes, re-recording).
    public static let optInVariables = ["PLEX_TEST_LIVE", "PLEX_TEST_PLAYBACK", "PLEX_TEST_TRANSCODE",
                                        "PLEX_TEST_MUTATIONS", "RECORD", "RECORD_CLIPS"]

    /// Also true with `PLEX_TEST_TOKEN`: a token given by hand is a request in itself.
    public static var requested: Bool {
        let environment = ProcessInfo.processInfo.environment
        if let token = environment["PLEX_TEST_TOKEN"], !token.isEmpty { return true }
        return optInVariables.contains { environment[$0] == "1" }
    }
}
