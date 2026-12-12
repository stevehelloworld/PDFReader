#if os(iOS)
import Foundation

/// Locations shared by the QA UI tests, free of machine-specific paths.
enum QAFixtures {
    /// Sample PDF (6 pages) the seeded recents entry points at.
    /// Order: `TEST_RUNNER_QA_SAMPLE_PDF` override, the repo fixture next to this file
    /// (`#filePath`-relative), then a copy inside the UI test bundle.
    static func samplePDFPath(env: [String: String] = ProcessInfo.processInfo.environment, file: String = #filePath) -> String {
        if let p = env["QA_SAMPLE_PDF"], !p.isEmpty { return p }
        let repoFixture = URL(fileURLWithPath: file).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/sample.pdf").path
        if FileManager.default.fileExists(atPath: repoFixture) { return repoFixture }
        if let bundled = Bundle(for: FixtureAnchor.self).url(forResource: "sample", withExtension: "pdf") { return bundled.path }
        return repoFixture
    }

    /// Default screenshot output directory (override with `TEST_RUNNER_QA_OUT`).
    static func outputDir(_ name: String, env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let p = env["QA_OUT"], !p.isEmpty { return p }
        return (NSTemporaryDirectory() as NSString).appendingPathComponent("comicp1-\(name)")
    }

    private final class FixtureAnchor {}
}
#endif
