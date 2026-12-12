#if os(iOS)
import Foundation
import XCTest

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

    static func ensureFirstPage(
        _ app: XCUIApplication,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let pageField = app.textFields.firstMatch
        XCTAssertTrue(
            pageField.waitForExistence(timeout: timeout),
            "page input field missing",
            file: file,
            line: line
        )
        guard pageField.exists else { return }

        let currentValue = pageField.value as? String ?? ""
        if currentValue == "1" {
            XCTAssertEqual(currentValue, "1", file: file, line: line)
            return
        }

        if pageField.isHittable {
            pageField.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
        } else {
            pageField.tap()
        }

        let deleteCount = max(currentValue.count + 1, 4)
        let clearSequence = String(repeating: XCUIKeyboardKey.delete.rawValue, count: deleteCount)
        pageField.typeText(clearSequence + "1\n")

        let deadline = Date().addingTimeInterval(timeout)
        let submitWaitDeadline = Date().addingTimeInterval(min(timeout * 0.5, 2.5))

        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        if app.keyboards.firstMatch.exists {
            for keyLabel in ["Return", "Go", "Done", "換行", "前往", "完成"] {
                let key = app.keyboards.buttons[keyLabel].firstMatch
                if key.exists && key.isHittable {
                    key.tap()
                    break
                }
            }
        }

        while Date() < submitWaitDeadline {
            if (pageField.value as? String) == "1" && !app.keyboards.firstMatch.exists {
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }

        if (pageField.value as? String) != "1" || app.keyboards.firstMatch.exists {
            let slider = app.sliders.firstMatch
            if slider.exists && slider.isHittable {
                slider.adjust(toNormalizedSliderPosition: 0.0)
            }
        }

        while Date() < deadline {
            if (pageField.value as? String) == "1" {
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }

        if (pageField.value as? String) == "1" {
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        }

        XCTAssertEqual(
            pageField.value as? String,
            "1",
            "expected reader to navigate to page 1",
            file: file,
            line: line
        )
    }
}
#endif
