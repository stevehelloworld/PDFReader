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
        if let overridePath = environment["QA_SAMPLE_PDF"], !overridePath.isEmpty {
            return overridePath
        }

        let baseFile = sourceFile ?? #filePath
        let fixturePath = URL(fileURLWithPath: baseFile)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures", isDirectory: true)
            .appendingPathComponent("sample.pdf", isDirectory: false)
            .path

        if fileManager.fileExists(atPath: fixturePath) {
            return fixturePath
        }

        let testBundle = bundle ?? Bundle(for: BundleToken.self)
        if let bundledPath = testBundle.path(forResource: "sample", ofType: "pdf")
            ?? testBundle.path(forResource: "sample", ofType: "pdf", inDirectory: "Fixtures") {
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
