import AppCore
import DesignSystem
import Foundation
import SwiftUI

/// Settings › About › Recent Problems: the problems Orpheum ran into lately (with the error codes
/// its alerts showed), and, on iPhone and Mac, Share Diagnostics: a text file the user reads first
/// and sends wherever they choose. (Automatic reports, while "Share diagnostics" is on, are
/// `DiagnosticsUploader`'s; see the privacy policy.)
struct DiagnosticsScreen: View {
    @State private var entries: [ErrorReporter.Entry] = []
    @State private var report: DiagnosticsFile?
    @State private var preparing = false
    @State private var confirmingClear = false

    var body: some View {
        Form {
            #if !os(tvOS)
            Section {
                if let report {
                    ShareLink(item: report, preview: SharePreview("Orpheum diagnostics")) {
                        Label("Send Diagnostics File", systemImage: "square.and.arrow.up")
                    }
                    Text(report.text.prefix(4000) + (report.text.count > 4000 ? "\n…" : ""))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(40)
                } else {
                    Button {
                        prepare()
                    } label: {
                        Label(preparing ? "Preparing…" : "Prepare Diagnostics File", systemImage: "doc.text.magnifyingglass")
                    }
                    .disabled(preparing)
                }
            } footer: {
                SettingsFooter("A text file of recent problems and Orpheum's log, with sign-in tokens, addresses and names removed, to attach to a support request. You see it before sending, and it goes only where you send it.")
            }
            #endif
            Section {
                if entries.isEmpty {
                    Text("No problems recorded.")
                        .foregroundStyle(Palette.textSecondary)
                } else {
                    ForEach(entries.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(entry.code).font(.system(.body, design: .monospaced))
                                Spacer()
                                Text(entry.date, style: .relative).foregroundStyle(Palette.textSecondary)
                            }
                            Text(entry.context).foregroundStyle(Palette.textSecondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            } header: {
                Text("Recent Problems")
            } footer: {
                SettingsFooter("The code matches the one an alert showed. Quote it when asking for help.")
            }
            if !entries.isEmpty {
                Section {
                    Button("Clear Recent Problems", role: .destructive) { confirmingClear = true }
                }
            }
        }
        .navigationTitle("Recent Problems")
        .task { entries = ErrorReporter.shared.entries() }
        .confirmationDialog("Clear the list of recent problems?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                ErrorReporter.shared.clear()
                entries = []
                report = nil
            }
        }
    }

    private func prepare() {
        preparing = true
        let version = AppVersion.display
        Task {
            let text = await Task.detached(priority: .userInitiated) { DiagnosticsReport.make(appVersion: version) }.value
            report = DiagnosticsFile(text: text)
            preparing = false
        }
    }
}

/// The report as a `.txt` file for the share sheet.
struct DiagnosticsFile: Transferable {
    let text: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { Data($0.text.utf8) }
            .suggestedFileName("Orpheum Diagnostics.txt")
    }
}
