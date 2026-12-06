import Foundation
import Testing
@testable import AppUI

/// The bundled legal texts (Settings > About) stay complete and in step with what the app links.
@Suite struct AcknowledgementTests {
    /// The repository root, from this file's path (Packages/AppUI/Tests/AppUITests/…).
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    static func repoFile(_ path: String) throws -> String {
        try String(contentsOf: repoRoot.appending(path: path), encoding: .utf8)
    }

    @Test func everyComponentHasItsLicenceTexts() throws {
        let components = Legal.components
        #expect(components.count > 20)
        #expect(Set(components.map(\.id)).count == components.count, "ids are unique")
        for component in components {
            #expect(!component.licenseFiles.isEmpty, "\(component.id)")
            for file in component.licenseFiles {
                let text = try #require(Legal.licenseText(file), "\(component.id): \(file) is bundled")
                #expect(text.count > 200, "\(component.id): \(file)")
            }
        }
    }

    /// The release workflow attaches these; the LGPL needs them for every LGPL component.
    @Test func lgplComponentsListTheirSource() {
        for component in Legal.components where component.isLGPL {
            #expect(!(component.sourceArchives ?? []).isEmpty, "\(component.id)")
            #expect(component.licenseFiles.contains { $0.hasPrefix("LGPL") }, "\(component.id) includes the LGPL text")
        }
    }

    @Test func bundledAppLicenceIsTheRepositoryLicence() throws {
        #expect(Legal.appLicense == (try Self.repoFile("LICENSE")))
    }

    /// PRIVACY.md is the privacy policy URL in App Store Connect; the app shows the same text.
    @Test func bundledPrivacyPolicyIsTheRepositoryPolicy() throws {
        // Says what error reports carry and how to turn them off (DiagnosticsUploader).
        #expect(Legal.privacyPolicy.contains("## Error reports"))
        #expect(Legal.privacyPolicy.contains("Share diagnostics"))
        #expect(Legal.privacyPolicy == (try Self.repoFile("PRIVACY.md")))
    }

    @Test func termsOfUseHaveNoPlaceholders() {
        #expect(Legal.termsOfUse.contains("Apache License 2.0"))
        #expect(!Legal.termsOfUse.contains("OWNER TO FILL"))
    }

    /// Updating MPVKit or GRDB fails here until acknowledgements.json (and docs/licenses.md) follow.
    @Test func versionsMatchThePackageManifests() throws {
        let playbackKit = try Self.repoFile("Packages/PlaybackKit/Package.swift")
        let mpvKit = try #require(Legal.component("mpvkit"))
        #expect(playbackKit.contains("MPVKit.git\", exact: \"\(mpvKit.version)\""))
        let libraryStore = try Self.repoFile("Packages/LibraryStore/Package.swift")
        let grdb = try #require(Legal.component("grdb"))
        #expect(libraryStore.contains("GRDB.swift.git\", exact: \"\(grdb.version)\""))
    }

    @Test func reflowJoinsWrappedLinesAndKeepsListItems() {
        let text = """
        # License

        Most files are under the
          LGPL, version 2.1.

        - first item
          continues here
        - second item
        (a) a clause
        1. numbered
        """
        #expect(LegalText.paragraphs(text) == [
            "License",
            "Most files are under the LGPL, version 2.1.",
            "- first item continues here\n- second item\n(a) a clause\n1. numbered",
        ])
    }
}
