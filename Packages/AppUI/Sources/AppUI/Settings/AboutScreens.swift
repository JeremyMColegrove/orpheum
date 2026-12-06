import AppCore
import DesignSystem
import Foundation
import SwiftUI

// Settings > About: the version, the source code, the app's licence (Apache 2.0), its terms of use
// (the custom EULA also entered in App Store Connect), the privacy policy and the acknowledgements. The texts are
// resources (Resources/Legal), so the screen and the release workflow read the same list
// (docs/licenses.md, .github/workflows/release.yml).

/// A third-party component of the shipped app, as `Resources/Legal/acknowledgements.json` lists it.
struct Acknowledgement: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let version: String
    /// SPDX-style, as the licence page shows it ("LGPL-2.1-or-later").
    let license: String
    let copyright: String
    let usedFor: String
    let homepage: URL
    /// Files in `Legal/Licenses`, shown in this order.
    let licenseFiles: [String]
    /// The exact sources, attached to every GitHub release (LGPL components).
    let sourceArchives: [URL]?

    var isLGPL: Bool { license.contains("LGPL") }
}

/// The legal texts bundled with the app.
enum Legal {
    static let sourceURL = URL(string: "https://github.com/JeremyMColegrove/orpheum")!
    static let releasesURL = URL(string: "https://github.com/JeremyMColegrove/orpheum/releases")!

    private struct List: Decodable { let components: [Acknowledgement] }

    /// Every component, in the file's order (LGPL ones first).
    static let components: [Acknowledgement] = {
        // Bundled with the app: missing or unreadable is a packaging bug, caught in Debug.
        do {
            guard let url = Bundle.module.url(forResource: "acknowledgements", withExtension: "json", subdirectory: "Legal") else {
                ErrorReporter.shared.expected("Legal/acknowledgements.json is not in the bundle", context: "About.acknowledgements")
                return []
            }
            return try JSONDecoder().decode(List.self, from: Data(contentsOf: url)).components
        } catch {
            ErrorReporter.shared.expected("Legal/acknowledgements.json unreadable: \(error)", context: "About.acknowledgements")
            return []
        }
    }()

    static func component(_ id: String) -> Acknowledgement? { components.first { $0.id == id } }

    /// A licence file's text, or nil when the bundle lacks it.
    static func licenseText(_ file: String) -> String? { text(file, in: "Legal/Licenses") }

    static var termsOfUse: String { text("EULA.txt", in: "Legal") ?? "" }
    /// The same text as PRIVACY.md at the repository root, which is the App Store privacy policy URL.
    static var privacyPolicy: String { text("PrivacyPolicy.md", in: "Legal") ?? "" }
    static var appLicense: String { licenseText("Apache-2.0.txt") ?? "" }

    private static func text(_ file: String, in folder: String) -> String? {
        let name = (file as NSString).deletingPathExtension
        let ext = (file as NSString).pathExtension
        guard let url = Bundle.module.url(forResource: name, withExtension: ext.isEmpty ? nil : ext, subdirectory: folder) else {
            ErrorReporter.shared.expected("\(folder)/\(file) is not in the bundle", context: "About.text")
            return nil
        }
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            ErrorReporter.shared.expected("\(folder)/\(file) unreadable: \(error)", context: "About.text")
            return nil
        }
    }
}

/// The pages under Settings > About.
enum LegalPage: Hashable {
    case appLicense, termsOfUse, privacyPolicy, acknowledgements
    case component(String)
}

/// The app's version, as the bundle states it ("0.1.0 (1)").
enum AppVersion {
    static var display: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }
}

/// Licence texts reflowed for reading: hard-wrapped lines joined into paragraphs, so the text fits
/// any width. A line that starts a list item or a heading starts a new line within its paragraph.
enum LegalText {
    static func paragraphs(_ text: String) -> [String] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var paragraphs: [String] = []
        var current: [String] = []
        func finish() {
            if !current.isEmpty { paragraphs.append(current.joined(separator: "\n")) }
            current = []
        }
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                finish()
            } else if line.hasPrefix("#") {
                // A Markdown heading is a paragraph of its own, without the marks.
                finish()
                current = [line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)]
                finish()
            } else if current.isEmpty || startsLine(line) {
                current.append(line)
            } else {
                current[current.count - 1] += " " + line
            }
        }
        finish()
        return paragraphs
    }

    /// "- item", "* item", "1. item", "(a) item", "a) item".
    private static func startsLine(_ line: String) -> Bool {
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("o ") { return true }
        return line.firstMatch(of: /^(\d+\.|\(?[a-z0-9]{1,3}\))\s/) != nil
    }
}

/// Settings > About.
struct AboutSettingsSections: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Section {
            LabeledContent("Version", value: AppVersion.display)
            #if os(tvOS)
            LabeledContent("Source Code", value: displayURL(Legal.sourceURL))
            #else
            Link(destination: Legal.sourceURL) {
                LabeledContent("Source Code", value: displayURL(Legal.sourceURL))
            }
            #endif
        } footer: {
            SettingsFooter("Orpheum is open source under the Apache License 2.0.")
        }
        Section {
            RouteLink(.legal(.appLicense), isRow: true) {
                LabeledContent("Licence", value: "Apache 2.0")
            }
            RouteLink("Privacy Policy", route: .legal(.privacyPolicy), isRow: true)
            RouteLink("Terms of Use", route: .legal(.termsOfUse), isRow: true)
            RouteLink("Acknowledgements", route: .legal(.acknowledgements), isRow: true)
        }
        Section {
            Toggle("Share diagnostics", isOn: $settings.shareDiagnostics)
            RouteLink("Recent Problems", route: .diagnostics, isRow: true)
        } header: {
            Text("Diagnostics")
        } footer: {
            SettingsFooter("When something goes wrong, Orpheum sends the developer a report of the error and its recent log through iCloud, with sign-in tokens, addresses and names removed, so it can be fixed. Nothing is sent while everything works.")
        }
    }
}

private func displayURL(_ url: URL) -> String {
    (url.host() ?? "") + url.path()
}

/// The open-source components, each opening its licence.
struct AcknowledgementsScreen: View {
    var body: some View {
        SettingsPage(title: "Acknowledgements", side: .symbol("text.book.closed")) {
            Section {
                ForEach(Legal.components) { component in
                    RouteLink(.legal(.component(component.id)), isRow: true) {
                        LabeledContent(component.name, value: component.license)
                    }
                }
            } footer: {
                SettingsFooter("Orpheum is built with these open-source projects. The exact source of every LGPL component, with its build scripts, is attached to each release at \(displayURL(Legal.releasesURL)).")
            }
        }
    }
}

/// What a legal page shows: a few lines about it, then the text in sections.
private struct LegalDocument {
    struct Part: Identifiable {
        let id: Int
        let heading: String?
        let paragraphs: [String]
    }

    let title: String
    var details: [String] = []
    var parts: [Part] = []

    init(_ page: LegalPage) {
        switch page {
        case .appLicense:
            title = "Licence"
            details = ["Orpheum's own code is licensed under the Apache License 2.0.", displayURL(Legal.sourceURL)]
            parts = [Part(id: 0, heading: nil, paragraphs: LegalText.paragraphs(Legal.appLicense))]
        case .termsOfUse:
            title = "Terms of Use"
            parts = [Part(id: 0, heading: nil, paragraphs: LegalText.paragraphs(Legal.termsOfUse))]
        case .privacyPolicy:
            title = "Privacy Policy"
            parts = [Part(id: 0, heading: nil, paragraphs: LegalText.paragraphs(Legal.privacyPolicy))]
        case .acknowledgements:
            title = "Acknowledgements"
        case let .component(id):
            guard let component = Legal.component(id) else {
                title = "Acknowledgements"
                return
            }
            title = component.name
            details = ["Version \(component.version)", "Licence: \(component.license)", component.copyright,
                       component.usedFor, displayURL(component.homepage)]
            if let archives = component.sourceArchives, !archives.isEmpty {
                details.append("Source: attached to each Orpheum release at \(displayURL(Legal.releasesURL)), from "
                               + archives.map { displayURL($0) }.joined(separator: ", "))
            }
            parts = component.licenseFiles.enumerated().map { index, file in
                Part(id: index, heading: component.licenseFiles.count > 1 ? Self.heading(file) : nil,
                     paragraphs: LegalText.paragraphs(Legal.licenseText(file) ?? ""))
            }
        }
    }

    /// "LGPL-3.0.txt" → "LGPL-3.0".
    private static func heading(_ file: String) -> String {
        (file as NSString).deletingPathExtension.replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "LGPL ", with: "LGPL-").replacingOccurrences(of: "GPL ", with: "GPL-")
    }
}

/// A licence or the terms of use, as readable text. On Apple TV every paragraph takes focus, so
/// the remote moves through the text and the page scrolls with it.
struct LegalTextScreen: View {
    let page: LegalPage
    @Environment(\.metrics) private var metrics

    var body: some View {
        let document = LegalDocument(page)
        let compact = metrics.layout == .compact
        let isTV = metrics.layout == .tv
        ScrollView {
            VStack(alignment: .leading, spacing: isTV ? 28 : 14) {
                if compact {
                    Text(document.title)
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                }
                if !document.details.isEmpty {
                    VStack(alignment: .leading, spacing: isTV ? 8 : 4) {
                        ForEach(document.details, id: \.self) { line in
                            Text(line).textRole(.caption).foregroundStyle(Palette.textSecondary)
                        }
                    }
                    .padding(.bottom, isTV ? 16 : 8)
                }
                ForEach(document.parts) { part in
                    if let heading = part.heading {
                        Text(heading)
                            .textRole(.headline)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.top, part.id == 0 ? 0 : (isTV ? 24 : 12))
                    }
                    ForEach(Array(part.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                        LegalParagraph(text: paragraph)
                    }
                }
            }
            #if !os(tvOS)
            .textSelection(.enabled)
            #endif
            .frame(maxWidth: isTV ? 1200 : 680, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, metrics.screenMargin)
            .padding(.top, compact ? PlatformActions.backButtonClearance : SettingsTitleRow.clearance(metrics))
            .padding(.bottom, isTV ? metrics.screenMarginVertical : 32)
        }
        .reportsScrollOffset()
        .macWindowTop()
        .background(Palette.background)
        .systemBackButton()
        .overlay(alignment: .top) {
            if !compact { SettingsTitleRow(title: document.title) }
        }
        .edgeToEdgeOnTV()
    }
}

/// One paragraph. On Apple TV it takes focus (the remote scrolls by paragraph) and brightens while focused.
private struct LegalParagraph: View {
    let text: String
    @FocusState private var focused: Bool

    var body: some View {
        Text(text)
            .textRole(.body)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            #if os(tvOS)
            .foregroundStyle(focused ? Palette.textBody : Palette.textSecondary)
            .focusable()
            .focused($focused)
            #else
            .foregroundStyle(Palette.textBody)
            #endif
    }
}
