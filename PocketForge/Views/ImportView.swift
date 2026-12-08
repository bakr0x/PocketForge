import SwiftUI
import UniformTypeIdentifiers

struct ImportView: View {
    @EnvironmentObject private var session: BuildSession
    @State private var showingFolderPicker = false
    @State private var pastedName = "ContentView.swift"
    @State private var pastedCode = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("From Files") {
                    Button {
                        showingFolderPicker = true
                    } label: {
                        Label("Import project folder", systemImage: "folder.badge.plus")
                    }
                    Text("Zip archives and loose files are supported in the full Phase 0 importer.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Paste code") {
                    TextField("File name", text: $pastedName)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextEditor(text: $pastedCode)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 180)
                    Button("Import pasted file") {
                        session.importPasted(name: pastedName, contents: pastedCode)
                    }
                    .disabled(pastedCode.isEmpty)
                }

                Section {
                    Label("Everything builds on this iPhone. Your code is never uploaded.",
                          systemImage: "lock.shield")
                        .font(.footnote)
                }
            }
            .navigationTitle("PocketForge")
            .fileImporter(isPresented: $showingFolderPicker,
                          allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result {
                    session.importFolder(at: url)
                }
            }
        }
    }
}
