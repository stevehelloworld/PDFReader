//
//  PDFViewerTests.swift
//  PDFViewerTests
//
//  Created by steveyeh on 2025/7/10.
//

import Testing
import Foundation
import CoreGraphics
import CoreText
import PDFKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
@testable import PDFViewer

struct PDFViewerTests {

    @Test func readingModeRTLFlags() {
        #expect(ReadingMode.twoPagesRTL.isRTL)
        #expect(!ReadingMode.twoPagesLTR.isRTL)
        #expect(!ReadingMode.singlePage.isRTL)
        #expect(ReadingMode.twoPagesLTR.isBookMode)
        #expect(!ReadingMode.singlePage.isBookMode)
    }

    @Test func pageTurnsAdvanceByVisibleSpread() {
        #expect(ReadingMode.twoPagesLTR.pageAfterTurn(from: 1, totalPages: 10, forward: true) == 2)
        #expect(ReadingMode.twoPagesLTR.pageAfterTurn(from: 2, totalPages: 10, forward: true) == 4)
        #expect(ReadingMode.twoPagesLTR.pageAfterTurn(from: 3, totalPages: 10, forward: true) == 4)
        #expect(ReadingMode.twoPagesRTL.pageAfterTurn(from: 4, totalPages: 10, forward: false) == 2)
        #expect(ReadingMode.twoPagesLTR.pageAfterTurn(from: 5, totalPages: 5, forward: true) == nil)
        #expect(ReadingMode.twoPagesLTR.pageAfterTurn(from: 2, totalPages: 5, forward: false) == 1)
        #expect(ReadingMode.twoPagesLTR.pageAfterTurn(from: 3, totalPages: 5, forward: false) == 1)
    }

    @Test @MainActor func modeSwitchCaptureUsesThePDFViewsVisiblePage() {
        let document = PDFDocument()
        for index in 0..<5 {
            document.insert(PDFPage(), at: index)
        }

        let pdfView = PDFView()
        pdfView.document = document
        pdfView.go(to: document.page(at: 3)!)
        let pageSource = PDFViewPageSource()
        pageSource.attach(pdfView)

        #expect(pageSource.currentPageNumber(in: document) == 4)
        pageSource.protect(pageNumber: 4, in: document)
        pageSource.detach(pdfView)

        let recreatedPDFView = PDFView()
        pageSource.attach(recreatedPDFView)
        recreatedPDFView.document = document

        #expect(pageSource.currentPageNumber(in: document) == 4)
        #expect(pageSource.shouldIgnorePageChange(pageNumber: 1, in: document))
        #expect(!pageSource.shouldIgnorePageChange(pageNumber: 4, in: document))

        pageSource.clearPageProtection(in: document)
        #expect(!pageSource.shouldIgnorePageChange(pageNumber: 1, in: document))
    }

    @Test @MainActor func pageProtectionLifecycleAllowsScrollAfterClearing() {
        let document = PDFDocument()
        for index in 0..<5 {
            document.insert(PDFPage(), at: index)
        }

        let pdfView = PDFView()
        pdfView.document = document
        pdfView.go(to: document.page(at: 2)!)
        let pageSource = PDFViewPageSource()
        pageSource.attach(pdfView)

        #expect(!pageSource.shouldIgnorePageChange(pageNumber: 1, in: document))
        #expect(pageSource.currentPageNumber(in: document) == 3)

        pageSource.protect(pageNumber: 3, in: document)
        #expect(pageSource.protectedPageNumber(in: document) == 3)
        #expect(pageSource.shouldIgnorePageChange(pageNumber: 1, in: document))
        #expect(pageSource.shouldIgnorePageChange(pageNumber: 4, in: document))
        #expect(!pageSource.shouldIgnorePageChange(pageNumber: 3, in: document))

        // While protected, PDFView reporting another page is ignored and returns protected page.
        pdfView.go(to: document.page(at: 0)!)
        #expect(pageSource.currentPageNumber(in: document) == 3)

        // Once cleared, subsequent scrolling updates current and remembered pages normally.
        pageSource.clearPageProtection(in: document)
        #expect(pageSource.protectedPageNumber(in: document) == nil)
        #expect(!pageSource.shouldIgnorePageChange(pageNumber: 1, in: document))
        #expect(!pageSource.shouldIgnorePageChange(pageNumber: 4, in: document))

        pdfView.go(to: document.page(at: 4)!)
        #expect(pageSource.currentPageNumber(in: document) == 5)
        #expect(pageSource.rememberedPageNumber(in: document) == 5)
    }

    @Test func pageProtectionIsScopedPerDocument() {
        let docA = PDFDocument()
        let docB = PDFDocument()
        for index in 0..<3 {
            docA.insert(PDFPage(), at: index)
            docB.insert(PDFPage(), at: index)
        }

        let pageSource = PDFViewPageSource()
        pageSource.protect(pageNumber: 2, in: docA)

        #expect(pageSource.protectedPageNumber(in: docA) == 2)
        #expect(pageSource.protectedPageNumber(in: docB) == nil)
        #expect(!pageSource.shouldIgnorePageChange(pageNumber: 1, in: docB))

        // Clearing an unrelated document must not drop protection on docA.
        pageSource.clearPageProtection(in: docB)
        #expect(pageSource.protectedPageNumber(in: docA) == 2)
        #expect(pageSource.shouldIgnorePageChange(pageNumber: 1, in: docA))

        pageSource.clearPageProtection(in: docA)
        #expect(pageSource.protectedPageNumber(in: docA) == nil)
        #expect(!pageSource.shouldIgnorePageChange(pageNumber: 1, in: docA))
    }

    @Test func pageProtectionIgnoresOutOfBoundsPage() {
        let document = PDFDocument()
        for index in 0..<3 {
            document.insert(PDFPage(), at: index)
        }

        let pageSource = PDFViewPageSource()
        pageSource.protect(pageNumber: 0, in: document)
        #expect(pageSource.protectedPageNumber(in: document) == nil)

        pageSource.protect(pageNumber: 99, in: document)
        #expect(pageSource.protectedPageNumber(in: document) == nil)
    }

    @Test func fitWidthScaleFactorHandlesRotationsSinglePage() {
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: 0, viewportWidth: 1200, isBookMode: false) == 2.0)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: 90, viewportWidth: 1200, isBookMode: false) == 1.5)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: 180, viewportWidth: 1200, isBookMode: false) == 2.0)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: 270, viewportWidth: 1200, isBookMode: false) == 1.5)
    }

    @Test func fitWidthScaleFactorHandlesNegativeAndOverflowRotations() {
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: -90, viewportWidth: 1200, isBookMode: false) == 1.5)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: -180, viewportWidth: 1200, isBookMode: false) == 2.0)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: -270, viewportWidth: 1200, isBookMode: false) == 1.5)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: 360, viewportWidth: 1200, isBookMode: false) == 2.0)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: 450, viewportWidth: 1200, isBookMode: false) == 1.5)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: -450, viewportWidth: 1200, isBookMode: false) == 1.5)
    }

    @Test func fitWidthScaleFactorAccountsForBookModeSpacing() {
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: 0, viewportWidth: 1216, isBookMode: true) == 1.0)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: 90, viewportWidth: 1216, isBookMode: true) == 0.75)
        #expect(PDFViewConfigurator.fitWidthScaleFactor(pageBounds: bounds, rotation: 270, viewportWidth: 1216, isBookMode: true) == 0.75)
    }

    @Test func fitWidthScaleFactorHandlesDegenerateInputs() {
        let zeroBounds = CGRect.zero
        let validBounds = CGRect(x: 0, y: 0, width: 600, height: 800)

        let zeroViewport = PDFViewConfigurator.fitWidthScaleFactor(pageBounds: validBounds, rotation: 0, viewportWidth: 0, isBookMode: false)
        #expect(zeroViewport.isFinite && zeroViewport > 0)

        let negativeViewport = PDFViewConfigurator.fitWidthScaleFactor(pageBounds: validBounds, rotation: 90, viewportWidth: -200, isBookMode: true)
        #expect(negativeViewport.isFinite && negativeViewport > 0)

        let nanViewport = PDFViewConfigurator.fitWidthScaleFactor(pageBounds: validBounds, rotation: 0, viewportWidth: .nan, isBookMode: false)
        #expect(nanViewport.isFinite && nanViewport > 0)

        let emptyPage = PDFViewConfigurator.fitWidthScaleFactor(pageBounds: zeroBounds, rotation: 90, viewportWidth: 800, isBookMode: false)
        #expect(emptyPage.isFinite && emptyPage > 0)
    }

    @Test @MainActor func applyZoomFitWidthUsesExplicitViewportWidthAndPageRotation() {
        let page = PDFPage()
        page.setBounds(CGRect(x: 0, y: 0, width: 600, height: 800), for: .mediaBox)
        page.rotation = 90

        let document = PDFDocument()
        document.insert(page, at: 0)

        let pdfView = PDFView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800))
        pdfView.document = document
        pdfView.go(to: page)

        PDFViewConfigurator.applyZoom(
            to: pdfView,
            level: .fitWidth,
            readingMode: .singlePage,
            viewportWidth: 800
        )
        #expect(!pdfView.autoScales)
        #expect(abs(pdfView.scaleFactor - 1.0) < 0.001)

        PDFViewConfigurator.applyZoom(
            to: pdfView,
            level: .fitWidth,
            readingMode: .singlePage,
            viewportWidth: nil
        )
        #expect(abs(pdfView.scaleFactor - 1.5) < 0.001)

        PDFViewConfigurator.applyZoom(
            to: pdfView,
            level: .fitWidth,
            readingMode: .singlePage,
            viewportWidth: 0
        )
        #expect(abs(pdfView.scaleFactor - 1.5) < 0.001)

        PDFViewConfigurator.applyZoom(
            to: pdfView,
            level: .fitWidth,
            readingMode: .singlePage,
            viewportWidth: .nan
        )
        #expect(abs(pdfView.scaleFactor - 1.5) < 0.001)
    }

    @Test func singlePageTurnsAdvanceOnePage() {
        #expect(ReadingMode.singlePage.pageAfterTurn(from: 2, totalPages: 10, forward: true) == 3)
        #expect(ReadingMode.singlePage.pageAfterTurn(from: 2, totalPages: 10, forward: false) == 1)
        #expect(ReadingMode.singlePage.pageAfterTurn(from: 1, totalPages: 10, forward: false) == nil)
    }

    @Test func zoomPercentageLevelsExcludeFitModes() {
        let levels = ZoomLevel.percentageLevels
        #expect(!levels.contains(.fitPage))
        #expect(!levels.contains(.fitWidth))
        #expect(levels.contains(.percent100))
        #expect(ZoomLevel.percent150.scaleFactor == 1.5)
    }

    @Test func recentFileIDStableWithBookmark() {
        let bm = Data([1, 2, 3, 4, 5])
        let a = RecentFile(path: "/tmp/a.pdf", name: "a.pdf", bookmarkData: bm)
        let b = RecentFile(path: "/other/a.pdf", name: "a.pdf", bookmarkData: bm)
        #expect(a.id == b.id)
    }

    @Test func recentFileProgressFraction() {
        var file = RecentFile(path: "/x", name: "x.pdf", currentPage: 5, totalPages: 10)
        #expect(file.progressFraction == 0.5)
        file.totalPages = 0
        #expect(file.progressFraction == 0)
    }

    @Test func recentFileLegacyDecodeWithoutNewFields() throws {
        let json = """
        {
          "id": "legacy",
          "path": "/docs/book.pdf",
          "name": "book.pdf",
          "lastOpened": 0,
          "currentPage": 3,
          "totalPages": 20,
          "readingMode": "twoPagesRTL"
        }
        """.data(using: .utf8)!

        // Encode date properly for decoder
        struct Payload: Encodable {
            let id: String
            let path: String
            let name: String
            let lastOpened: Date
            let currentPage: Int
            let totalPages: Int
            let readingMode: String
        }
        let data = try JSONEncoder().encode(
            Payload(
                id: "legacy",
                path: "/docs/book.pdf",
                name: "book.pdf",
                lastOpened: Date(),
                currentPage: 3,
                totalPages: 20,
                readingMode: "twoPagesRTL"
            )
        )
        let file = try JSONDecoder().decode(RecentFile.self, from: data)
        #expect(file.currentPage == 3)
        #expect(file.readingMode == "twoPagesRTL")
        #expect(file.isContinuous == false)
        #expect(file.appearance == ReadingAppearance.automatic.rawValue)
        _ = json
    }
}

struct AutoSpreadPolicyTests {
    @Test func spreadsOnlyWhenWideAndSidebarHidden() {
        // Wide reader, sidebar collapsed: spread, keeping RTL preference.
        #expect(AutoSpreadPolicy.mode(readerWidth: 800, windowWidth: 800, isRegularWidth: true,
                                      userPinnedMode: false, spreadPreference: .twoPagesRTL) == .twoPagesRTL)
        #expect(AutoSpreadPolicy.mode(readerWidth: 800, windowWidth: 800, isRegularWidth: true,
                                      userPinnedMode: false, spreadPreference: .singlePage) == .twoPagesLTR)
        // Sidebar open (reader narrower than window): back to single page.
        #expect(AutoSpreadPolicy.mode(readerWidth: 860, windowWidth: 1180, isRegularWidth: true,
                                      userPinnedMode: false, spreadPreference: .twoPagesRTL) == .singlePage)
        // Too narrow.
        #expect(AutoSpreadPolicy.mode(readerWidth: 600, windowWidth: 600, isRegularWidth: true,
                                      userPinnedMode: false, spreadPreference: .twoPagesLTR) == .singlePage)
        // Manual choice wins; compact width has no opinion.
        #expect(AutoSpreadPolicy.mode(readerWidth: 900, windowWidth: 900, isRegularWidth: true,
                                      userPinnedMode: true, spreadPreference: .twoPagesLTR) == nil)
        #expect(AutoSpreadPolicy.mode(readerWidth: 874, windowWidth: 874, isRegularWidth: false,
                                      userPinnedMode: false, spreadPreference: .twoPagesLTR) == nil)
    }
}

private final class ScopeSpy: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var startCalls: [URL] = []
    private(set) var stopCalls: [URL] = []

    func recordStart(_ url: URL) -> Bool {
        lock.lock()
        startCalls.append(url)
        lock.unlock()
        return true
    }

    func recordStop(_ url: URL) {
        lock.lock()
        stopCalls.append(url)
        lock.unlock()
    }
}

struct SecurityScopedURLResolverTests {
    @Test func securityScopedAccessTrackerRefcountingAndDoubleRelease() {
        let spy = ScopeSpy()
        let tracker = SecurityScopedAccessTracker(
            startScope: { spy.recordStart($0) },
            stopScope: { spy.recordStop($0) },
            isReadable: { _ in false }
        )

        let urlA = URL(fileURLWithPath: "/tmp/books/a.pdf")
        let equivalentURLA = URL(fileURLWithPath: "/tmp/books/sub/../a.pdf")

        // Two overlapping accesses to the same standardized path start scope once.
        #expect(tracker.startAccess(urlA))
        #expect(tracker.startAccess(equivalentURLA))
        #expect(spy.startCalls.count == 1)
        #expect(spy.stopCalls.isEmpty)
        #expect(tracker.activeRefCount(for: urlA) == 2)

        // Releasing first reference keeps access alive for the second.
        tracker.stopAccess(equivalentURLA)
        #expect(spy.stopCalls.isEmpty)
        #expect(tracker.activeRefCount(for: urlA) == 1)

        // Releasing second reference stops access once.
        tracker.stopAccess(urlA)
        #expect(spy.stopCalls.count == 1)
        #expect(tracker.activeRefCount(for: urlA) == 0)

        // Double-release is a safe no-op and never underflows.
        tracker.stopAccess(urlA)
        #expect(spy.stopCalls.count == 1)
        #expect(tracker.activeRefCount(for: urlA) == 0)

        // Handle-based double-release must not decrement a sibling handle's refcount.
        let handle1 = tracker.acquireHandle(urlA)
        let handle2 = tracker.acquireHandle(equivalentURLA)
        #expect(handle1 != nil)
        #expect(handle2 != nil)
        #expect(spy.startCalls.count == 2)
        #expect(tracker.activeRefCount(for: urlA) == 2)

        handle1?.release()
        handle1?.release()
        #expect(spy.stopCalls.count == 1)
        #expect(tracker.activeRefCount(for: urlA) == 1)

        handle2?.release()
        handle2?.release()
        #expect(spy.stopCalls.count == 2)
        #expect(tracker.activeRefCount(for: urlA) == 0)

        // stopAll stops each unique active resource once regardless of refcount.
        let urlB = URL(fileURLWithPath: "/tmp/books/b.pdf")
        #expect(tracker.startAccess(urlA))
        #expect(tracker.startAccess(equivalentURLA))
        #expect(tracker.startAccess(urlB))
        #expect(tracker.activeRefCount(for: urlA) == 2)
        #expect(tracker.activeRefCount(for: urlB) == 1)

        tracker.stopAll()
        #expect(spy.stopCalls.count == 4)
        #expect(tracker.activeRefCount(for: urlA) == 0)
        #expect(tracker.activeRefCount(for: urlB) == 0)
    }
}

// MARK: - Batch 4 Regression Tests (#9, #10, #11)

private final class ConcurrencyCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private(set) var maxObserved = 0

    func enter() -> Int {
        lock.lock()
        current += 1
        if current > maxObserved {
            maxObserved = current
        }
        let snapshot = current
        lock.unlock()
        return snapshot
    }

    func leave() {
        lock.lock()
        current -= 1
        lock.unlock()
    }
}

struct Batch4FixesTests {
    #if os(macOS)
    private func srgbComponents(
        of color: NSColor,
        darkMode: Bool
    ) throws -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        let appearanceName: NSAppearance.Name = darkMode ? .darkAqua : .aqua
        let appearance = try #require(NSAppearance(named: appearanceName))
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        let srgb = try #require(resolved)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        srgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (r, g, b, a)
    }
    #elseif os(iOS)
    private func srgbComponents(
        of color: UIColor,
        darkMode: Bool
    ) throws -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        let traits = UITraitCollection(userInterfaceStyle: darkMode ? .dark : .light)
        let resolved = color.resolvedColor(with: traits)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        #expect(resolved.getRed(&r, green: &g, blue: &b, alpha: &a))
        return (r, g, b, a)
    }
    #endif

    private func makePDFDocument(pageTexts: [String]) throws -> PDFDocument {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 300, height: 400)
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))

        for text in pageTexts {
            context.beginPDFPage(nil)
            let attr = CFAttributedStringCreate(
                nil,
                text as CFString,
                [kCTFontAttributeName: CTFontCreateWithName("Helvetica" as CFString, 18, nil)] as CFDictionary
            )
            if let attr {
                let line = CTLineCreateWithAttributedString(attr)
                context.textPosition = CGPoint(x: 24, y: 340)
                CTLineDraw(line, context)
            }
            context.endPDFPage()
        }
        context.closePDF()

        return try #require(PDFDocument(data: data as Data))
    }

    // #9: Light mode stays bright under OS Dark Mode, and inverted mode yields dark after inversion.
    @Test func readerBackgroundColorsHandleLightNightAndInvertedModes() throws {
        let lightInLightMode = try srgbComponents(of: PDFViewConfigurator.backgroundColor(for: .light), darkMode: false)
        let lightInDarkMode = try srgbComponents(of: PDFViewConfigurator.backgroundColor(for: .light), darkMode: true)
        #expect(lightInLightMode.r > 0.95 && lightInLightMode.g > 0.95 && lightInLightMode.b > 0.95)
        #expect(lightInDarkMode.r > 0.95 && lightInDarkMode.g > 0.95 && lightInDarkMode.b > 0.95)
        #expect(lightInDarkMode.a > 0.99)

        let nightInLightMode = try srgbComponents(of: PDFViewConfigurator.backgroundColor(for: .night), darkMode: false)
        let nightInDarkMode = try srgbComponents(of: PDFViewConfigurator.backgroundColor(for: .night), darkMode: true)
        #expect(nightInLightMode.r < 0.2 && nightInLightMode.g < 0.2 && nightInLightMode.b < 0.2)
        #expect(nightInDarkMode.r < 0.2 && nightInDarkMode.g < 0.2 && nightInDarkMode.b < 0.2)

        // AppearanceFilterOverlay applies white difference blend (1 - c); pre-inversion ~0.88 yields ~0.12 dark.
        let invertedPreBlend = try srgbComponents(of: PDFViewConfigurator.backgroundColor(for: .inverted), darkMode: false)
        #expect(invertedPreBlend.r > 0.8 && invertedPreBlend.g > 0.8 && invertedPreBlend.b > 0.8)
        let invertedOnScreenR = 1.0 - invertedPreBlend.r
        let invertedOnScreenG = 1.0 - invertedPreBlend.g
        let invertedOnScreenB = 1.0 - invertedPreBlend.b
        #expect(invertedOnScreenR < 0.2 && invertedOnScreenG < 0.2 && invertedOnScreenB < 0.2)

        #if os(iOS)
        for mode in ReadingAppearance.allCases {
            #expect(PageCurlReaderView.background(for: mode) == PDFViewConfigurator.backgroundColor(for: mode))
        }
        #endif
    }

    // #10: Bounded concurrency and cancellation for thumbnail rendering.
    @Test func thumbnailRenderLimiterBoundsConcurrencyAndCancelsWaiters() async {
        let boundedLimiter = ThumbnailRenderLimiter(maxConcurrent: 2)
        let counter = ConcurrencyCounter()

        let results = await withTaskGroup(of: Int?.self) { group in
            for idx in 0..<6 {
                group.addTask {
                    await boundedLimiter.run {
                        _ = counter.enter()
                        Thread.sleep(forTimeInterval: 0.03)
                        counter.leave()
                        return idx
                    }
                }
            }
            var collected: [Int] = []
            for await item in group {
                if let item {
                    collected.append(item)
                }
            }
            return collected
        }

        #expect(results.count == 6)
        #expect(counter.maxObserved >= 1 && counter.maxObserved <= 2)

        // Cancelled waiting task returns nil without running its render closure.
        let singleLimiter = ThumbnailRenderLimiter(maxConcurrent: 1)
        let acquired = await singleLimiter.acquire()
        #expect(acquired)

        let cancelledCounter = ConcurrencyCounter()
        let waiterTask = Task {
            await singleLimiter.run {
                _ = cancelledCounter.enter()
                cancelledCounter.leave()
                return 99
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        waiterTask.cancel()
        let cancelledValue = await waiterTask.value
        await singleLimiter.release()

        #expect(cancelledValue == nil)
        #expect(cancelledCounter.maxObserved == 0)
    }

    // #11: Zero-length / non-advancing match guard and safe selection page lookup.
    @Test func searchMatcherGuardsZeroLengthAndNonAdvancingMatches() throws {
        let normal = PDFSearchMatcher.matchRanges(of: "cat", in: "Cat and catalog")
        #expect(normal == [NSRange(location: 0, length: 3), NSRange(location: 8, length: 3)])

        #expect(PDFSearchMatcher.matchRanges(of: "   \n\t ", in: "hello").isEmpty)

        // Combining mark against precomposed / decomposed text must terminate cleanly.
        _ = PDFSearchMatcher.matchRanges(of: "\u{0301}", in: "e\u{0301}clair")

        var zeroCalls = 0
        let zeroLengthMatches = PDFSearchMatcher.collectRanges(inLength: 10) { remaining in
            zeroCalls += 1
            return NSRange(location: remaining.location, length: 0)
        }
        #expect(zeroLengthMatches.isEmpty)
        #expect(zeroCalls == 1)

        var backwardsCalls = 0
        let backwardsMatches = PDFSearchMatcher.collectRanges(inLength: 10) { remaining in
            backwardsCalls += 1
            if backwardsCalls == 1 {
                return NSRange(location: 2, length: 2)
            }
            return NSRange(location: 1, length: 2) // behind remaining.location (4)
        }
        #expect(backwardsMatches == [NSRange(location: 2, length: 2)])
        #expect(backwardsCalls == 2)

        let docA = try makePDFDocument(pageTexts: ["Alpha page", "Beta target page"])
        let docB = try makePDFDocument(pageTexts: ["Other document"])
        let page2 = try #require(docA.page(at: 1))
        let page2Text = try #require(page2.string as NSString?)
        let range = page2Text.range(of: "target")
        #expect(range.location != NSNotFound)
        let selection = try #require(page2.selection(for: range))

        #expect(PDFSearchMatcher.pageNumber(for: selection, in: docA) == 2)
        #expect(PDFSearchMatcher.pageNumber(for: selection, in: docB) == nil)
    }
}
