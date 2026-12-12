#if os(iOS)
import XCTest

/// CBZ comic archive reader flow: open 6-page sample.cbz, verify page count, single-page,
/// two-page LTR spread rules, and two-page RTL drag directions.
/// Works with Reduce Motion both off (PageCurlReader) and on (PDFKitView).
/// Env (via TEST_RUNNER_ prefix): QA_SAMPLE_CBZ (6-page CBZ fixture), QA_OUT (screenshots).
final class CBZReaderUITests: XCTestCase {
    var out: String { QAFixtures.outputDir("cbz") }
    var app: XCUIApplication!

    var samplePath: String { QAFixtures.sampleCBZPath() }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func recentsArgument() throws -> String {
        XCTAssertTrue(FileManager.default.fileExists(atPath: samplePath), "sample CBZ missing at \(samplePath)")
        let entry: [String: Any] = [
            "id": "qa-sample-cbz",
            "path": samplePath,
            "name": "sample.cbz",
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

    func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
        try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(out)/cbz-\(name).png"))
    }

    var page: String { app.textFields.firstMatch.value as? String ?? "?" }
    var curlReader: XCUIElement { app.descendants(matching: .any)["PageCurlReader"] }

    /// Point inside the reader (not the window: on iPad the library column sits on the left).
    /// Uses PageCurlReader when active and falls back to the PDFKitView / detail-column reader
    /// region when Reduce Motion is enabled.
    func point(_ x: CGFloat, _ y: CGFloat = 0.42) -> XCUICoordinate {
        if curlReader.exists {
            let f = curlReader.frame
            if f.width > 0 && f.height > 0 {
                return curlReader.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
            }
        }

        let win = app.windows.firstMatch
        let winFrame = win.frame
        let detailBounds = fallbackReaderFrame(in: winFrame)

        if let pdfScroll = app.scrollViews.allElementsBoundByIndex.first(where: { el in
            guard el.exists else { return false }
            let f = el.frame
            return f.width >= detailBounds.width * 0.7
                && f.height >= winFrame.height * 0.3
                && f.minX >= detailBounds.minX - 2
        }) {
            return pdfScroll.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
        }

        let px = detailBounds.minX + detailBounds.width * x
        let py = detailBounds.minY + detailBounds.height * y
        return win.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: px - winFrame.minX, dy: py - winFrame.minY))
    }

    private func fallbackReaderFrame(in winFrame: CGRect) -> CGRect {
        var minX = winFrame.minX
        var maxX = winFrame.maxX
        var minY = winFrame.minY
        var maxY = winFrame.maxY

        let detailNavBar = app.navigationBars["sample.cbz"].firstMatch
        if detailNavBar.exists, detailNavBar.frame.width > 0 {
            minX = max(minX, detailNavBar.frame.minX)
            maxX = min(maxX, detailNavBar.frame.maxX)
            minY = max(minY, detailNavBar.frame.maxY)
        } else {
            let sidebarNavBar = app.navigationBars["書庫"].firstMatch
            if sidebarNavBar.exists, sidebarNavBar.frame.width > 0, sidebarNavBar.frame.maxX < winFrame.maxX * 0.7 {
                minX = max(minX, sidebarNavBar.frame.maxX)
            }
            for nb in app.navigationBars.allElementsBoundByIndex where nb.exists && nb.frame.maxX > minX + 1 {
                minY = max(minY, nb.frame.maxY)
            }
        }

        for query in [app.sliders, app.textFields, app.buttons] {
            for el in query.allElementsBoundByIndex where el.exists {
                let f = el.frame
                if f.height > 0, f.minY > winFrame.midY, f.maxX > minX + 1 {
                    maxY = min(maxY, f.minY)
                }
            }
        }

        let width = maxX - minX
        let height = maxY - minY
        guard width > 40, height > 100 else {
            return CGRect(x: minX, y: winFrame.minY, width: max(1, maxX - minX), height: max(1, winFrame.height))
        }
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    func drag(_ from: CGFloat, _ to: CGFloat, velocity: XCUIGestureVelocity = .fast) {
        point(from).press(forDuration: 0.05, thenDragTo: point(to), withVelocity: velocity, thenHoldForDuration: 0)
        sleep(2)
    }

    @discardableResult
    func waitForPage(_ expected: String, timeout: TimeInterval = 3) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if page == expected { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return page == expected
    }

    func pick(_ mode: String) {
        let button = app.buttons[mode].firstMatch
        if button.exists && button.isHittable {
            button.tap()
        } else {
            let settings = app.buttons["閱讀設定"].firstMatch
            XCTAssertTrue(settings.waitForExistence(timeout: 5), "閱讀設定 button missing")
            settings.tap()
            XCTAssertTrue(button.waitForExistence(timeout: 5), "mode button '\(mode)' missing in 閱讀設定 menu")
            button.tap()
        }
        sleep(2)
    }

    @MainActor func testCBZReaderFlow() throws {
        app = XCUIApplication()
        app.launchArguments = [
            "-recentPDFFiles_v2", try recentsArgument(),
            "-readingProgress_v1", "<7b7d>",
        ]
        app.launch()
        XCUIDevice.shared.orientation = .portrait

        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS 'sample.cbz'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8), "sample.cbz entry not shown in library")
        row.tap()

        // Reader appears (works for both PageCurlReader and Reduce Motion PDFKitView).
        let pageField = app.textFields.firstMatch
        XCTAssertTrue(pageField.waitForExistence(timeout: 10), "reader did not appear after opening sample.cbz")
        XCTAssertFalse(app.alerts.firstMatch.exists, "unexpected error alert when opening sample.cbz")
        sleep(2)
        QAFixtures.ensureFirstPage(app)

        XCTAssertTrue(waitForPage("1", timeout: 3), "CBZ reader should open on page 1 (got \(page))")
        XCTAssertEqual(page, "1", "CBZ reader should open on page 1")

        let totalPagesText = app.staticTexts["/ 6"].firstMatch
        XCTAssertTrue(totalPagesText.waitForExistence(timeout: 5), "total pages '/ 6' should be displayed")
        shot("01-single-p1")

        // Single page: drag left turns forward, drag right turns back.
        pick("單頁")
        XCTAssertEqual(page, "1", "single page mode should start on page 1")
        drag(0.9, 0.1)
        XCTAssertTrue(waitForPage("2"), "single page: drag left should turn forward to page 2 (got \(page))")
        XCTAssertEqual(page, "2")
        shot("02-single-p2")
        drag(0.1, 0.9)
        XCTAssertTrue(waitForPage("1"), "single page: drag right should turn back to page 1 (got \(page))")
        XCTAssertEqual(page, "1")

        // Two pages, left to right: cover [1] alone, then spreads [2-3], [4-5], [6].
        pick("雙頁左至右")
        XCTAssertEqual(page, "1", "LTR spread should start on cover page 1")
        shot("03-ltr-cover")
        drag(0.9, 0.1)
        XCTAssertTrue(waitForPage("2"), "LTR: cover page 1 should advance to spread 2-3 (got \(page))")
        XCTAssertEqual(page, "2")
        shot("04-ltr-p2-3")
        drag(0.9, 0.1)
        XCTAssertTrue(waitForPage("4"), "LTR: spread 2-3 should advance two pages to 4-5 (got \(page))")
        XCTAssertEqual(page, "4")
        shot("05-ltr-p4-5")
        drag(0.9, 0.1)
        XCTAssertTrue(waitForPage("6"), "LTR: spread 4-5 should advance two pages to last page 6 (got \(page))")
        XCTAssertEqual(page, "6")
        shot("06-ltr-p6")
        drag(0.9, 0.1)
        XCTAssertEqual(page, "6", "LTR: cannot advance past last page 6")
        drag(0.1, 0.9)
        XCTAssertTrue(waitForPage("4"), "LTR: drag right should turn back to spread 4-5 (got \(page))")
        XCTAssertEqual(page, "4")

        // Two pages, right to left: drag right turns forward, drag left turns back.
        pick("雙頁右至左")
        XCTAssertEqual(page, "4", "switching to RTL should preserve spread 4-5")
        shot("07-rtl-p4-5")
        drag(0.1, 0.9)
        XCTAssertTrue(waitForPage("6"), "RTL: drag right turns forward (got \(page))")
        XCTAssertEqual(page, "6", "RTL: drag right turns forward")
        shot("08-rtl-p6")
        drag(0.1, 0.9)
        XCTAssertEqual(page, "6", "RTL: cannot advance past last page 6")
        drag(0.9, 0.1)
        XCTAssertTrue(waitForPage("4"), "RTL: drag left turns back (got \(page))")
        XCTAssertEqual(page, "4", "RTL: drag left turns back")
        drag(0.9, 0.1)
        XCTAssertTrue(waitForPage("2"), "RTL: drag left turns back two pages to spread 2-3 (got \(page))")
        XCTAssertEqual(page, "2", "RTL: drag left turns back two pages")
        drag(0.9, 0.1)
        XCTAssertTrue(waitForPage("1"), "RTL: drag left returns to cover page 1 (got \(page))")
        XCTAssertEqual(page, "1", "RTL: drag left returns to cover page 1")
        shot("09-rtl-cover")
        drag(0.1, 0.9)
        XCTAssertTrue(waitForPage("2"), "RTL: drag right from cover turns forward to spread 2-3 (got \(page))")
        XCTAssertEqual(page, "2", "RTL: drag right from cover turns forward")
        drag(0.9, 0.1)
        XCTAssertTrue(waitForPage("1"), "RTL: drag left returns to cover page 1 (got \(page))")
        XCTAssertEqual(page, "1")
    }
}
#endif
