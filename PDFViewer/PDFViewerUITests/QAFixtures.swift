#if os(iOS)
import Foundation

enum QAFixtures {
    private final class BundleToken {}

    static func samplePDFPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default,
        bundle: Bundle? = nil,
        sourceFile: String? = nil
    ) -> String {
        sampleFixturePath(
            envKey: "QA_SAMPLE_PDF",
            resourceName: "sample",
            resourceExtension: "pdf",
            environment: environment,
            fileManager: fileManager,
            bundle: bundle,
            sourceFile: sourceFile ?? #filePath
        )
    }

    static func sampleCBZPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default,
        bundle: Bundle? = nil,
        sourceFile: String? = nil
    ) -> String {
        sampleFixturePath(
            envKey: "QA_SAMPLE_CBZ",
            resourceName: "sample",
            resourceExtension: "cbz",
            environment: environment,
            fileManager: fileManager,
            bundle: bundle,
            sourceFile: sourceFile ?? #filePath
        )
    }

    private static func sampleFixturePath(
        envKey: String,
        resourceName: String,
        resourceExtension: String,
        environment: [String: String],
        fileManager: FileManager,
        bundle: Bundle?,
        sourceFile: String
    ) -> String {
        if let overridePath = environment[envKey], !overridePath.isEmpty {
            return overridePath
        }

        let fixturePath = URL(fileURLWithPath: sourceFile)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures", isDirectory: true)
            .appendingPathComponent("\(resourceName).\(resourceExtension)", isDirectory: false)
            .path

        if fileManager.fileExists(atPath: fixturePath) {
            return fixturePath
        }

        let testBundle = bundle ?? Bundle(for: BundleToken.self)
        if let bundledPath = testBundle.path(forResource: resourceName, ofType: resourceExtension)
            ?? testBundle.path(forResource: resourceName, ofType: resourceExtension, inDirectory: "Fixtures") {
            return bundledPath
        }

        return fixturePath
    }

    static func outputDir(
        _ name: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let overrideDir = environment["QA_OUT"], !overrideDir.isEmpty {
            return overrideDir
        }

        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("comicp1-\(name)", isDirectory: true)
            .path
    }
}
#endif
