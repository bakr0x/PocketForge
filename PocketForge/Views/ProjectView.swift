import SwiftUI

struct ProjectView: View {
    @EnvironmentObject private var session: BuildSession

    var body: some View {
        NavigationStack {
            Group {
                if let project = session.detected {
                    Form {
                        Section("Detected project") {
                            LabeledContent("Name", value: project.imported.displayName)
                            LabeledContent("Kind", value: project.kind.rawValue)
                            ForEach(SourceLanguage.allCases, id: \.self) { language in
                                if let files = project.sourcesByLanguage[language], !files.isEmpty {
                                    LabeledContent(language.rawValue,
                                                   value: "\(files.count) file(s)")
                                }
                            }
                            LabeledContent("Resources", value: "\(project.resources.count)")
                        }

                        Section("Build settings") {
                            TextField("App name", text: $session.settings.appName)
                            TextField("Bundle ID", text: $session.settings.bundleIdentifier)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                            TextField("Minimum iOS", text: $session.settings.minimumOSVersion)
                                .keyboardType(.decimalPad)
                            Picker("Optimization", selection: $session.settings.optimization) {
                                ForEach(BuildSettings.Optimization.allCases, id: \.self) {
                                    Text($0.rawValue).tag($0)
                                }
                            }
                        }

                        if !project.redFlags.isEmpty {
                            Section("Heads up") {
                                ForEach(project.redFlags) { flag in
                                    Label(flag.message, systemImage: "exclamationmark.triangle")
                                        .font(.footnote)
                                }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("No project yet",
                                           systemImage: "folder",
                                           description: Text("Import code from the Import tab."))
                }
            }
            .navigationTitle("Project")
        }
    }
}
