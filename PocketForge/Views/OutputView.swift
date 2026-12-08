import SwiftUI

struct OutputView: View {
    @EnvironmentObject private var session: BuildSession

    var body: some View {
        NavigationStack {
            Group {
                if let ipa = session.outputIPA {
                    Form {
                        Section("Unsigned IPA") {
                            LabeledContent("File", value: ipa.lastPathComponent)
                            ShareLink(item: ipa) {
                                Label("Export / share IPA", systemImage: "square.and.arrow.up")
                            }
                        }
                        Section {
                            Text("This IPA is intentionally unsigned. Sign and install it with your own method.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    ContentUnavailableView("Nothing built yet",
                                           systemImage: "shippingbox",
                                           description: Text("Build a project and the unsigned IPA will appear here."))
                }
            }
            .navigationTitle("Output")
        }
    }
}
