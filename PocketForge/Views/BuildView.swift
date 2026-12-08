import SwiftUI

struct BuildView: View {
    @EnvironmentObject private var session: BuildSession

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List(session.log.entries) { entry in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: icon(for: entry.severity))
                            .foregroundStyle(color(for: entry.severity))
                        Text(entry.text)
                            .font(.system(.footnote, design: .monospaced))
                    }
                }
                .listStyle(.plain)

                Divider()
                Button {
                    session.build()
                } label: {
                    if session.isBuilding {
                        ProgressView()
                    } else {
                        Label("Build unsigned IPA", systemImage: "hammer.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(session.detected == nil || session.isBuilding)
                .padding()
            }
            .navigationTitle("Build")
        }
    }

    private func icon(for severity: Diagnostic.Severity) -> String {
        switch severity {
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle"
        case .error: return "xmark.octagon"
        }
    }

    private func color(for severity: Diagnostic.Severity) -> Color {
        switch severity {
        case .info: return .secondary
        case .warning: return .orange
        case .error: return .red
        }
    }
}
