import Foundation

/// Turns a detected project into an ordered, inspectable build plan.
/// Pure value transformation — no compiler is run here.
struct BuildPlanner {
    func plan(for project: DetectedProject, settings: BuildSettings) -> BuildPlan {
        var steps: [BuildStep] = project.redFlags.map { .diagnostic($0) }

        let baseFlags = [
            "-target", "arm64-apple-ios\(settings.minimumOSVersion)",
            settings.optimization.rawValue,
        ]

        var objectNames: [String] = []
        for language in SourceLanguage.allCases where language != .metal {
            for source in project.sourcesByLanguage[language] ?? [] {
                let objectName = source.deletingPathExtension().lastPathComponent + ".o"
                objectNames.append(objectName)
                steps.append(.compile(CompileStep(
                    source: source,
                    language: language,
                    flags: baseFlags + languageFlags(for: language),
                    objectOutputName: objectName)))
            }
        }

        steps.append(.link(LinkStep(
            objectNames: objectNames,
            frameworks: ["Foundation", "UIKit", "SwiftUI"],
            executableName: settings.appName)))

        if !project.resources.isEmpty {
            steps.append(.copyResources(project.resources))
        }
        steps.append(.package(appName: settings.appName))

        return BuildPlan(settings: settings, steps: steps)
    }

    private func languageFlags(for language: SourceLanguage) -> [String] {
        switch language {
        case .swift: return ["-parse-as-library"]
        case .objectiveC, .objectiveCPlusPlus: return ["-fobjc-arc"]
        case .cPlusPlus: return ["-std=c++20"]
        case .c, .metal: return []
        }
    }
}
