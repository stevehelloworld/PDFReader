#if os(iOS)
import XCTest

/// Verifies that ReadingProgressStore restores the local reading page after app relaunch
/// even when the RecentFile launch argument resets currentPage to 1.
/// Sample PDF fixture comes from QAFixtures (override via TEST_RUNNER_QA_SAMPLE_PDF).
final class ReadingProgressRestoreUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func recentsArgument(samplePath: String) throws -> String {
        let entry: [String: Any] = [
            "id": "qa-sample",
            "path": samplePath,
            "name": (samplePath as NSString).lastPathComponent,
            "lastOpened": 815000000.0,
            "currentPage": 1,
            "totalPages": 6,
            "readingMode": "singlePage",
            "isContinuous": false,
            "appearance": "automatic",
            "zoomLevel": "fitPage",
        ]
        let json = try JSONSerialization.data(withJSONObject: [entry], options: [.sortedKeys])
        return "<" + json.map { String(format: "%02x", $0) }.joined() + ">"
    }

    @MainActor
    private var reader: XCUIElement {
        app.descendants(matching: .any)["PageCurlReader"]
    }

    @MainActor
    private var pageField: XCUIElement {
        app.textFields.firstMatch
    }

    /// Point inside the reader (not the window: on iPad the library column sits on the left).
    @MainActor
    private func point(_ x: CGFloat, _ y: CGFloat = 0.42) -> XCUICoordinate {
        let target = reader.exists ? reader : app.windows.firstMatch
        return target.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }

    @MainActor
    private func drag(_ from: CGFloat, _ to: CGFloat, velocity: XCUIGestureVelocity = .fast) {
        point(from).press(forDuration: 0.05, thenDragTo: point(to), withVelocity: velocity, thenHoldForDuration: 0)
        sleep(2)
    }

    @MainActor
    private func currentPageNumber(file: StaticString = #filePath, line: UInt = #line) -> Int? {
        guard pageField.waitForExistence(timeout: 8),
              let raw = pageField.value as? String,
              let number = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            XCTFail(
                "Failed to read numeric page from page text field (value: \(String(describing: pageField.value)))",
                file: file,
                line: line
            )
            return nil
        }
        return number
    }

    @MainActor
    private func openSamplePDF(rowQuery: String, launchArguments: [String]) {
        app = XCUIApplication()
        app.launchArguments = launchArguments
        app.launch()
        XCUIDevice.shared.orientation = .portrait

        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS[c] %@", rowQuery)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8), "Expected recent row matching '\(rowQuery)'")
        row.tap()
        sleep(3)

        _ = reader.waitForExistence(timeout: 2)
        XCTAssertTrue(pageField.waitForExistence(timeout: 8), "Expected reader page field after opening PDF")
    }

    @MainActor
    func testReadingProgressRestoresAfterRelaunch() throws {
        let samplePath = QAFixtures.samplePDFPath()
        guard FileManager.default.fileExists(atPath: samplePath) else {
            throw XCTSkip("sample fixture missing")
        }

        let launchArgs = ["-recentPDFFiles_v2", try recentsArgument(samplePath: samplePath)]
        let fileName = ((samplePath as NSString).lastPathComponent as NSString).deletingPathExtension
        let rowQuery = fileName.isEmpty ? "sample" : fileName

        // 1. First launch: open the PDF (RecentFile currentPage is fixed at 1).
        openSamplePDF(rowQuery: rowQuery, launchArguments: launchArgs)

        guard let initialPage = currentPageNumber() else { return }

        // 2. Turn to a different page != 1 (forward if possible; backward if already on the last page).
        if initialPage < 6 {
            drag(0.9, 0.1)
            if let afterForward = currentPageNumber(), afterForward == initialPage, initialPage > 2 {
                drag(0.1, 0.9)
            }
        } else {
            drag(0.1, 0.9)
        }

        // Wait 3 seconds for ReadingProgressStore debounce & persistence.
        sleep(3)

        guard let savedPage = currentPageNumber() else { return }
        XCTAssertNotEqual(savedPage, initialPage, "Expected page to change after turning (was \(initialPage))")
        XCTAssertNotEqual(savedPage, 1, "Expected target page to differ from RecentFile currentPage (1)")

        // 3. Terminate and relaunch with the same launchArguments (currentPage fixed at 1).
        app.terminate()
        openSamplePDF(rowQuery: rowQuery, launchArguments: launchArgs)

        guard let restoredPage = currentPageNumber() else { return }
        XCTAssertEqual(
            restoredPage,
            savedPage,
            "Expected ReadingProgressStore to restore page \(savedPage) after relaunch, got \(restoredPage)"
        )
    }
}
#endif
