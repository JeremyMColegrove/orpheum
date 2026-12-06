import Foundation
import LibraryStore
import MediaCore
import os
import PlexKit

// The composition root: the only AppCore file that names a concrete backend. Adding a backend
// (e.g. Jellyfin) means adding its provider here; everything else in AppCore uses MediaCore's
// `AccountProvider` and `MediaServerBackend`.

public extension AppModel {
    /// Builds the live model for an app target.
    /// `version` defaults to the app bundle's marketing version.
    static func live(deviceName: String,
                     version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0") -> AppModel {
        // Apple's diagnostics about this app (crashes, hangs), kept on the device for Share Diagnostics.
        MetricKitSubscriber.shared.start()
        let accounts = AccountStore(store: KeychainStore())
        let identifier: String
        do {
            identifier = try accounts.clientIdentifier()
        } catch {
            // Without a stored identifier sign-in still works for this launch.
            ErrorReporter.shared.record(error, context: "App.clientIdentifier")
            identifier = UUID().uuidString
        }
        let client = ClientIdentity.make(clientIdentifier: identifier, deviceName: deviceName, version: version)
        let settings = AppSettings(store: UserDefaultsSettingsStore())
        // Reports to the developer when something goes wrong, while the user shares diagnostics.
        DiagnosticsUploader.shared.start(sender: CloudKitReportSender.fromBundle(), enabled: settings.shareDiagnostics)
        settings.onShareDiagnosticsChange = { DiagnosticsUploader.shared.setEnabled($0) }
        return AppModel(
            provider: PlexAccountProvider(client: client, allowInsecureConnections: settings.allowInsecureConnections),
            accounts: accounts,
            developerSessionDirectory: DeveloperSession.liveDirectory,
            settings: settings,
            makeStore: {
                // Caches: disposable (tvOS may purge it); a lost cache costs one full sync.
                guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
                do {
                    return try LibraryStore.open(at: caches.appendingPathComponent("LibraryCache/library.sqlite"))
                } catch {
                    // Falls back to an in-memory cache: everything works, but each launch syncs in full.
                    ErrorReporter.shared.record(error, context: "App.openCache")
                    return nil
                }
            },
            makeDownloads: DownloadManager.live(settings: settings)
        )
    }
}
