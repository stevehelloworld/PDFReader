#if os(iOS)
import XCTest

final class ThumbnailGridUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private var out: String {
        if let dir = ProcessInfo.processInfo.environment["QA_OUT"], !dir.isEmpty {
            return dir
        }
        return QAFixtures.outputDir("thumbs")
    }

    private func recentsArgument(id: String, path: String, name: String) throws -> String {
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "sample file missing at \(path)")
        let entry: [String: Any] = [
            "id": id,
            "path": path,
            "name": name,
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

    private func saveScreenshot(named filename: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = filename
        attachment.lifetime = .keepAlways
        add(attachment)

        try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        let destination = URL(fileURLWithPath: out, isDirectory: true)
            .appendingPathComponent(filename, isDirectory: false)
        try? screenshot.pngRepresentation.write(to: destination)
    }

    private func runThumbnailGridTest(
        id: String,
        samplePath: String,
        rowLabelMatch: String,
        screenshotFilename: String
    ) throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "-recentPDFFiles_v2",
            try recentsArgument(
                id: id,
                path: samplePath,
                name: (samplePath as NSString).lastPathComponent
            ),
        ]
        app.launch()
        XCUIDevice.shared.orientation = .portrait

        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", rowLabelMatch)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8), "library row '\(rowLabelMatch)' missing")
        row.tap()

        XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: 10), "reader did not appear")
        XCTAssertFalse(app.alerts.firstMatch.exists, "unexpected alert when opening sample")
        sleep(1)
        QAFixtures.ensureFirstPage(app)

        let browseButton = app.buttons["縮圖與目錄"].firstMatch
        XCTAssertTrue(browseButton.waitForExistence(timeout: 5), "縮圖與目錄 button missing")
        browseButton.tap()

        let browseNavBar = app.navigationBars["瀏覽"].firstMatch
        let browseHeader = app.staticTexts["瀏覽"].firstMatch
        XCTAssertTrue(
            browseNavBar.waitForExistence(timeout: 5) || browseHeader.exists,
            "browse sheet '瀏覽' header missing"
        )

        sleep(3)
        saveScreenshot(named: screenshotFilename)

        let thumbnailButtons = app.buttons.matching(NSPredicate(format: "label MATCHES %@", "^第 [0-9]+ 頁$"))
        XCTAssertGreaterThanOrEqual(
            thumbnailButtons.count,
            3,
            "expected at least 3 thumbnail buttons in browse sheet, got \(thumbnailButtons.count)"
        )
    }

    @MainActor func testPDFThumbnailGrid() throws {
        try runThumbnailGridTest(
            id: "qa-sample-pdf-thumbs",
            samplePath: QAFixtures.samplePDFPath(),
            rowLabelMatch: "sample",
            screenshotFilename: "thumbs-pdf.png"
        )
    }

    @MainActor func testCBZThumbnailGrid() throws {
        try runThumbnailGridTest(
            id: "qa-sample-cbz-thumbs",
            samplePath: QAFixtures.sampleCBZPath(),
            rowLabelMatch: "sample.cbz",
            screenshotFilename: "thumbs-cbz.png"
        )
    }
}
#endif
