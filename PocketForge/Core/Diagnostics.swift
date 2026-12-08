import Foundation
import Combine

struct Diagnostic: Identifiable {
    enum Severity: String { case info, warning, error }

    let id = UUID()
    let severity: Severity
    let message: String
    let file: URL?
    let line: Int?

    init(_ severity: Severity, _ message: String, file: URL? = nil, line: Int? = nil) {
        self.severity = severity
        self.message = message
        self.file = file
        self.line = line
    }
}

/// Append-only build log, streamed to the Build tab.
@MainActor
final class BuildLog: ObservableObject {
    struct Entry: Identifiable {
        let id = UUID()
        let date: Date
        let text: String
        let severity: Diagnostic.Severity
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var diagnostics: [Diagnostic] = []

    func log(_ text: String, severity: Diagnostic.Severity = .info) {
        entries.append(Entry(date: Date(), text: text, severity: severity))
    }

    func report(_ diagnostic: Diagnostic) {
        diagnostics.append(diagnostic)
        let location = diagnostic.file.map { " [\($0.lastPathComponent)]" } ?? ""
        log(diagnostic.message + location, severity: diagnostic.severity)
    }

    func reset() {
        entries.removeAll()
        diagnostics.removeAll()
    }

    var plainText: String {
        entries.map { "[\($0.severity.rawValue)] \($0.text)" }.joined(separator: "\n")
    }
}
