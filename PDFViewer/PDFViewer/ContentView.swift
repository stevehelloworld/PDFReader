import SwiftUI
import PDFKit
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif

struct ContentView: View {
    #if os(macOS)
    @State private var columnVisibility: NavigationSplitViewVisibility = .detailOnly
    #endif
    // Document session
    @State private var document: PDFDocument?
    @State private var currentFileURL: URL?
    @State private var activeSecurityScopedURL: URL?
    @State private var currentFileName: String?
    @State private var currentFileID: String?
    @State private var currentBookmark: Data?
    @State private var currentBookID: String?

    // Reader state
    @State private var readingMode: ReadingMode = .singlePage
    @State private var isContinuous = false
    @State private var currentPage = 1
    @State private var pdfViewPageSource = PDFViewPageSource()
    @State private var totalPages = 0
    @State private var pageInputText = ""
    @State private var currentZoom: ZoomLevel = .fitPage
    @State private var appearance: ReadingAppearance = .automatic

    // Chrome
    @State private var isToolbarHidden = false
    @State private var showSidebar = false
    @State private var sidebarTab: SidebarTab = .thumbnails
    @State private var showSearch = false
    @State private var showScrubber = true
    @State private var isFilePickerPresented = false
    @State private var showAcknowledgements = false
    #if os(iOS)
    @State private var iOSColumnVisibility: NavigationSplitViewVisibility = .all
    @State private var columnVisibilityBeforeFullscreen: NavigationSplitViewVisibility?
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .sidebar
    @AppStorage("librarySortOrder") private var librarySortOrderRaw = LibrarySortOrder.recent.rawValue
    /// True once the user explicitly picks a reading mode for this book; auto spread then stays off.
    @State private var isModeUserPinned = false
    /// The book's own (saved or user-picked) mode; auto spread never overwrites it on disk.
    @State private var userModeBaseline: ReadingMode = .singlePage
    @State private var readerWidth: CGFloat = 0
    @State private var windowWidth: CGFloat = 0
    /// The display's fold in global coordinates (iOS 27.1+ `.division` region); nil elsewhere.
    @State private var foldDivision: CGRect?
    /// Top of the reader area (below its navigation bar), global; places the fold panel.
    @State private var readerTopY: CGFloat = 0
    /// Pinned spread that `FoldLayoutPolicy` swapped for single page when the user reopened the library.
    @State private var foldForcedSingleFrom: ReadingMode?
    /// Global frame of the reader control bar, to keep its buttons off the fold.
    @State private var controlsBarFrame: CGRect = .zero
    #endif

    // Search
    @State private var searchQuery = ""
    @State private var searchResults: [PDFSelection] = []
    @State private var selectedResultIndex = 0
    @State private var isSearching = false
    @State private var searchProgress = 0
    @State private var searchPageCount = 0
    @State private var pendingSelection: PDFSelection?

    // Loading / errors
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showError = false

    // Progress debounce
    @State private var saveTask: Task<Void, Never>?
    @State private var searchTask: Task<Void, Never>?
    @State private var activeLoadRequest: UUID?
    @State private var progressSaveGuard = ReadingProgressSaveGuard()
    @State private var lastLocalPageChangeTimestamp: Double?

    @ObservedObject private var historyManager = PDFHistoryManager.shared
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif
    @ScaledMetric(relativeTo: .body) private var pageFieldWidth: CGFloat = 48
    @ScaledMetric(relativeTo: .body) private var toolbarPageFieldWidth: CGFloat = 44
    @ScaledMetric(relativeTo: .body) private var zoomPickerWidth: CGFloat = 96

    var body: some View {
        Group {
            #if os(macOS)
            macOSRoot
            #else
            iOSRoot
            #endif
        }
        .alert(String(localized: "錯誤"), isPresented: $showError) {
            Button(String(localized: "確定"), role: .cancel) {}
            if document == nil {
                Button(String(localized: "開啟檔案")) { openFile() }
            }
        } message: {
            if let errorMessage {
                Text(errorMessage)
            }
        }
        .sheet(isPresented: $showAcknowledgements) {
            AcknowledgementsView()
                #if os(macOS)
                .frame(minWidth: 480, idealWidth: 560, minHeight: 420, idealHeight: 540)
                #endif
        }
        .onChange(of: currentPage) { oldPage, newPage in
            guard oldPage != newPage else { return }
            pageInputText = "\(newPage)"
            scheduleSaveProgress()
            let shouldRecord = progressSaveGuard.shouldRecord(newPage: newPage)
            if shouldRecord, let bookID = currentBookID {
                ReadingProgressStore.shared.record(pageIndex: newPage - 1, for: bookID)
                lastLocalPageChangeTimestamp = ReadingProgressStore.shared.entry(for: bookID)?.updatedAt
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: ReadingProgressStore.progressDidChangeExternallyNotification,
                object: ReadingProgressStore.shared
            )
        ) { notification in
            handleExternalProgressUpdate(notification)
        }
        .onChange(of: readingMode) { _, _ in scheduleSaveProgress() }
        .onChange(of: isContinuous) { _, _ in scheduleSaveProgress() }
        .onChange(of: appearance) { _, _ in scheduleSaveProgress() }
        .onChange(of: currentZoom) { _, _ in scheduleSaveProgress() }
        .onChange(of: showSearch) { _, isShown in
            if !isShown {
                cancelSearch()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || phase == .inactive {
                saveTask?.cancel()
                saveCurrentProgress()
                ReadingProgressStore.shared.flush()
            }
        }
        .onDisappear {
            saveTask?.cancel()
            cancelSearch()
            activeLoadRequest = nil
            saveCurrentProgress()
            if let bookID = currentBookID, ReadingProgressStore.shared.activeBookID == bookID {
                ReadingProgressStore.shared.activeBookID = nil
            }
            releaseActiveSecurityScopedURL()
        }
        .modifier(OpenURLModifier { url in
            Task { await loadPDF(from: url) }
        })
        #if os(macOS)
        .focusedSceneValue(\.readerCommands, ReaderCommands(
            openFile: openFile,
            previousPage: goToPreviousPage,
            nextPage: goToNextPage,
            toggleSidebar: { withAnimation { showSidebar.toggle() } },
            toggleSearch: {
                withAnimation {
                    if showSearch {
                        closeSearch()
                    } else {
                        showSearch = true
                    }
                }
            },
            toggleContinuous: { isContinuous.toggle() },
            zoomIn: zoomIn,
            zoomOut: zoomOut,
            zoomActualSize: { currentZoom = .percent100 },
            zoomFitPage: { currentZoom = .fitPage },
            zoomFitWidth: { currentZoom = .fitWidth },
            showAcknowledgements: { showAcknowledgements = true },
            hasDocument: document != nil
        ))
        #endif
    }

    // MARK: - macOS layout

    #if os(macOS)
    private var macOSRoot: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            if let document {
                DocumentSidebarView(
                    document: document,
                    currentPage: $currentPage,
                    selectedTab: $sidebarTab,
                    onSelectPage: goToPage
                )
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 320)
            } else {
                Color.clear.frame(width: 0)
            }
        } detail: {
            VStack(spacing: 0) {
                if document != nil, !isToolbarHidden {
                    readingModeButtonSelector(maxWidth: 720)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.bar)
                }

                readerContainer
            }
                .frame(minWidth: 480, minHeight: 360)
                .navigationTitle(currentFileName ?? "ComicPDFReader")
                .toolbar { macToolbar }
                .toolbar(isToolbarHidden ? .hidden : .automatic, for: .windowToolbar)
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in
                    isToolbarHidden = true
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
                    isToolbarHidden = false
                }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: showSidebar) { _, visible in
            withAnimation {
                columnVisibility = visible && document != nil ? .all : .detailOnly
            }
        }
        .onChange(of: document != nil) { _, hasDoc in
            if !hasDoc {
                closeSearch()
                showSidebar = false
                columnVisibility = .detailOnly
            }
        }
        .sheet(isPresented: $showSearch) {
            if let document {
                searchSheet(document: document)
                    .frame(minWidth: 360, minHeight: 420)
            }
        }
    }

    @ToolbarContentBuilder
    private var macToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            if document != nil {
                Button {
                    withAnimation { showSidebar.toggle() }
                } label: {
                    Label(String(localized: "側邊欄"), systemImage: "sidebar.left")
                }
                .help(String(localized: "縮圖與目錄"))

                pageNavigationControls
            }
        }

        ToolbarItemGroup(placement: .principal) {
            if document != nil {
                continuousToggle
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if document != nil {
                Button {
                    showSearch = true
                } label: {
                    Label(String(localized: "搜尋"), systemImage: "magnifyingglass")
                }
                .help(String(localized: "搜尋 PDF"))

                appearanceMenu
                zoomControls
                Button(action: toggleReaderChrome) {
                    Label(fullscreenLabel, systemImage: fullscreenIcon)
                }
                .help(fullscreenLabel)

                Button(action: openFile) {
                    Label(String(localized: "開啟"), systemImage: "doc.badge.plus")
                }
                .help(String(localized: "選擇要開啟的 PDF 檔案"))
            } else {
                Button(action: openFile) {
                    Label(String(localized: "開啟檔案"), systemImage: "doc.badge.plus")
                }
            }

            Button {
                showAcknowledgements = true
            } label: {
                Label(String(localized: "致謝與授權"), systemImage: "info.circle")
            }
            .help(String(localized: "致謝與授權"))
        }
    }
    #endif

    // MARK: - iOS layout

    #if os(iOS)
    private var iOSRoot: some View {
        NavigationSplitView(
            columnVisibility: $iOSColumnVisibility,
            preferredCompactColumn: $preferredCompactColumn
        ) {
            LibraryView(
                historyManager: historyManager,
                selectedFileID: currentFileID,
                isLoading: isLoading,
                sortOrder: librarySortOrder,
                onOpen: openFile,
                onOpenRecent: { file in openFromLibrary(file) },
                onRemoveRecent: { historyManager.removeFile(id: $0.id) },
                onClearRecents: { historyManager.clearAll() }
            )
            .navigationTitle(String(localized: "書庫"))
            .navigationSplitViewColumnWidth(min: 280, ideal: 300, max: 320)
            .toolbar { libraryToolbar }
        } detail: {
            iOSDetail
        }
        .navigationSplitViewStyle(.balanced)
        .onGeometryWidthChange { windowWidth = $0; applyAutoSpread() }
        .onChange(of: horizontalSizeClass) { _, _ in applyAutoSpread() }
        .modifier(FoldDivisionReader { foldDivision = $0 })
        .onChange(of: foldDivision) { _, _ in applyFoldLayout(.layoutChanged) }
        .onChange(of: readingMode) { _, _ in applyFoldLayout(.layoutChanged) }
        .onChange(of: iOSColumnVisibility) { old, new in
            if old == .detailOnly, new != .detailOnly {
                applyFoldLayout(.sidebarOpenedByUser)
            } else if old != .detailOnly, new == .detailOnly {
                applyFoldLayout(.sidebarClosedByUser)
            }
        }
        .onChange(of: document != nil) { _, hasDocument in
            if !hasDocument {
                closeSearch()
            }
            preferredCompactColumn = hasDocument ? .detail : .sidebar
        }
        .onChange(of: isToolbarHidden) { _, hidden in
            // Fullscreen reading also collapses the library column at regular width.
            if hidden {
                columnVisibilityBeforeFullscreen = iOSColumnVisibility
                iOSColumnVisibility = .detailOnly
            } else if let previous = columnVisibilityBeforeFullscreen {
                iOSColumnVisibility = previous
                columnVisibilityBeforeFullscreen = nil
            }
        }
        .sheet(isPresented: $isFilePickerPresented) {
            DocumentPicker { url in
                Task { await loadPDF(from: url) }
            }
        }
        .sheet(isPresented: centeredSheet($showSearch)) {
            if let document { iOSSearchPanel(document: document) }
        }
        .sheet(isPresented: centeredSheet($showSidebar)) {
            if let document { iOSBrowsePanel(document: document) }
        }
        .overlay { foldReaderPanel }
    }

    /// Search and page browser present as the system's centered sheet, except on fold
    /// displays, where `foldReaderPanel` shows them beside the fold instead.
    private func centeredSheet(_ isShown: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { isShown.wrappedValue && foldDivision == nil }, set: { isShown.wrappedValue = $0 })
    }

    private static let foldPanelMargin: CGFloat = 8

    /// Fold displays (a vertical `.division`): search and page browser fill the reader area
    /// trailing the fold (below the reader's navigation bar), so nothing in them lies on the fold band.
    @ViewBuilder
    private var foldReaderPanel: some View {
        if let fold = foldDivision, let document, showSearch || showSidebar {
            GeometryReader { proxy in
                let origin = proxy.frame(in: .global).origin
                let leading = max(0, fold.maxX - origin.x) + Self.foldPanelMargin
                Group {
                    if showSearch {
                        foldPanelChrome(title: String(localized: "搜尋"), close: { closeSearch() }) {
                            searchSheet(document: document)
                        }
                    } else {
                        foldPanelChrome(title: String(localized: "瀏覽"), close: { showSidebar = false }) {
                            browseContent(document: document)
                        }
                    }
                }
                .background(Color(uiColor: .systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 12)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("FoldReaderPanel")
                .padding(.leading, leading)
                .padding(.top, max(0, readerTopY - origin.y))
                .padding([.trailing, .bottom], Self.foldPanelMargin)
            }
            .ignoresSafeArea(edges: .bottom)
            .transition(.move(edge: .trailing))
        }
    }

    /// The fold panel's own header: a NavigationStack inside the detail column would hand its
    /// toolbar to the reader's navigation bar, putting 完成 on the far side of the fold.
    private func foldPanelChrome<Content: View>(
        title: String, close: @escaping () -> Void, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 0) {
            ZStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                HStack {
                    Button(String(localized: "完成"), action: close).buttonStyle(.bordered)
                    Spacer()
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 52)
            Divider()
            content()
        }
    }

    private func browseContent(document: PDFDocument) -> some View {
        DocumentSidebarView(
            document: document,
            currentPage: $currentPage,
            selectedTab: $sidebarTab,
            onSelectPage: { page in
                goToPage(page)
                showSidebar = false
            }
        )
    }

    private func iOSSearchPanel(document: PDFDocument) -> some View {
        NavigationStack {
            searchSheet(document: document)
                .navigationTitle(String(localized: "搜尋"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "完成")) { closeSearch() }
                    }
                }
        }
    }

    private func iOSBrowsePanel(document: PDFDocument) -> some View {
        NavigationStack {
            browseContent(document: document)
            .navigationTitle(String(localized: "瀏覽"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "完成")) { showSidebar = false }
                }
            }
        }
    }

    /// Right column: the reader, or an empty state when no book is selected.
    @ViewBuilder
    private var iOSDetail: some View {
        if document == nil, !isLoading {
            ContentUnavailableView {
                Label(String(localized: "選一本開始讀"), systemImage: "books.vertical")
            } description: {
                Text(String(localized: "從左側書庫選擇一本 PDF。"))
            }
        } else {
            readerContainer
                .onGeometryWidthChange { readerWidth = $0; applyAutoSpread() }
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { readerTopY = proxy.frame(in: .global).minY }
                        .onChange(of: proxy.frame(in: .global).minY) { _, y in readerTopY = y }
                })
                .navigationTitle(currentFileName ?? "ComicPDFReader")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { iOSToolbar }
                .modifier(HorizontalReaderToolbar())
                .toolbar(isToolbarHidden ? .hidden : .automatic, for: .navigationBar)
                .toolbar(isToolbarHidden ? .hidden : .automatic, for: .bottomBar)
                .statusBarHidden(isToolbarHidden)
                .safeAreaInset(edge: .bottom) {
                    if document != nil, !isToolbarHidden, !isCompactHeight {
                        // Compact height: controls live in the navigation bar instead.
                        iOSReaderControls
                    }
                }
        }
    }

    @ToolbarContentBuilder
    private var libraryToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                showAcknowledgements = true
            } label: {
                Image(systemName: "info.circle")
            }
            .accessibilityLabel(String(localized: "致謝與授權"))
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                Picker(String(localized: "排序"), selection: $librarySortOrderRaw) {
                    ForEach(LibrarySortOrder.allCases) { order in
                        Text(order.label).tag(order.rawValue)
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
            .accessibilityLabel(String(localized: "排序"))

            Button(action: openFile) {
                Image(systemName: "doc.badge.plus")
            }
            .accessibilityLabel(String(localized: "匯入 PDF"))
        }
    }

    private var librarySortOrder: LibrarySortOrder {
        LibrarySortOrder(rawValue: librarySortOrderRaw) ?? .recent
    }

    /// Selecting the book that is already open only navigates; it never reloads,
    /// so page and reading state survive.
    private func openFromLibrary(_ file: RecentFile) {
        if file.id == currentFileID, document != nil {
            preferredCompactColumn = .detail
            return
        }
        Task { await openRecent(file) }
    }

    /// Reader-column toolbar: reading tools only (library actions live in the left column).
    @ToolbarContentBuilder
    private var iOSToolbar: some ToolbarContent {
        if document != nil, isCompactHeight {
            // Compact height (iPhone landscape): reader controls merge into the nav bar,
            // so there is one bar to hide and the PDF keeps the rest of the screen.
            ToolbarItem(placement: .principal) {
                HStack(spacing: 10) {
                    if totalPages > 1 {
                        Slider(
                            value: Binding(
                                get: { Double(currentPage) },
                                set: { goToPage(Int($0.rounded())) }
                            ),
                            in: 1...Double(totalPages),
                            step: 1
                        )
                        .controlSize(.small)
                        .frame(minWidth: 120, maxWidth: 240)
                        .accessibilityLabel(String(localized: "頁碼"))
                    }
                    iOSPageField
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                }
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if document != nil, isCompactHeight {
                iOSModeMenu
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                Button(action: toggleReaderChrome) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .accessibilityLabel(String(localized: "全螢幕閱讀"))
                .accessibilityShowsLargeContentViewer()
            }
            if document != nil {
                Button {
                    showSidebar = true
                } label: {
                    Image(systemName: "square.grid.2x2")
                }
                .accessibilityLabel(String(localized: "縮圖與目錄"))
                Button { showSearch = true } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel(String(localized: "搜尋"))
                Menu {
                    readingModeMenuContent
                    Toggle(String(localized: "連續捲動"), isOn: continuousSelection)
                    Divider()
                    appearanceMenuContent
                    Divider()
                    zoomMenuContent
                    Divider()
                    Button {
                        showAcknowledgements = true
                    } label: {
                        Label(String(localized: "致謝與授權"), systemImage: "doc.text")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(String(localized: "閱讀設定"))
            }
        }
    }

    private var isRegularWidth: Bool { horizontalSizeClass == .regular }

    private var iOSPageField: some View {
        HStack(spacing: 4) {
            TextField(String(localized: "頁碼"), text: $pageInputText)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .frame(minWidth: pageFieldWidth, maxWidth: pageFieldWidth * 1.5)
                .fixedSize(horizontal: true, vertical: false)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submitPageInput() }

            Text("/ \(totalPages)")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .layoutPriority(1)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var iOSFullscreenButton: some View {
        Button(action: toggleReaderChrome) {
            Label(String(localized: "全螢幕閱讀"), systemImage: "arrow.up.left.and.arrow.down.right")
                .font(.body.weight(.semibold))
                .frame(maxWidth: isRegularWidth ? nil : .infinity, minHeight: isRegularWidth ? 44 : 48)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityLabel(String(localized: "全螢幕閱讀"))
    }

    private var isCompactHeight: Bool { verticalSizeClass == .compact }
    private var isAccessibilityType: Bool { dynamicTypeSize.isAccessibilitySize }

    /// Icon-only fullscreen toggle for the single-row layouts.
    private var iOSFullscreenIconButton: some View {
        Button(action: toggleReaderChrome) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                // Fixed glyph size: the 44pt circle must not overflow at AX sizes;
                // the large content viewer covers enlarged display.
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Color.accentColor, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "全螢幕閱讀"))
        .accessibilityShowsLargeContentViewer()
    }

    /// Inline icon buttons for the reading mode (compact height, default type sizes).
    private var iOSInlineModeButtons: some View {
        HStack(spacing: 6) {
            ForEach(ReadingMode.allCases) { mode in
                let isSelected = readingMode == mode
                Button {
                    selectReadingMode(mode)
                } label: {
                    readingModeSymbol(for: mode)
                        .font(.system(size: 17, weight: .semibold))
                        .frame(minWidth: 44, minHeight: 36)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.045),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.label)
                .accessibilityHint(mode.description)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityShowsLargeContentViewer {
                    readingModeSymbol(for: mode)
                    Text(mode.label)
                }
            }
        }
    }

    /// Reading mode collapsed into one icon-only Menu (accessibility type sizes).
    private var iOSModeMenu: some View {
        Menu {
            readingModeMenuContent
        } label: {
            readingModeSymbol(for: readingMode)
                .font(.system(size: 20, weight: .semibold))
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(String(localized: "閱讀模式"))
        .accessibilityValue(readingMode.label)
        .accessibilityShowsLargeContentViewer {
            readingModeSymbol(for: readingMode)
            Text(readingMode.label)
        }
    }

    @ViewBuilder
    private var iOSReaderControls: some View {
        Group {
            if isCompactHeight || isAccessibilityType {
                // Single row: mode | page | fullscreen icon. Keeps PDF visible in
                // landscape and keeps AX sizes on screen without scrolling.
                HStack(alignment: .center, spacing: 12) {
                    if isAccessibilityType {
                        iOSModeMenu
                    } else {
                        iOSInlineModeButtons
                    }
                    if isCompactHeight, totalPages > 1 {
                        // Landscape: the page scrubber joins this row instead of
                        // taking its own band above it.
                        Slider(
                            value: Binding(
                                get: { Double(currentPage) },
                                set: { goToPage(Int($0.rounded())) }
                            ),
                            in: 1...Double(totalPages),
                            step: 1
                        )
                        .controlSize(.small)
                        .frame(minWidth: 120)
                    } else {
                        Spacer(minLength: 8)
                    }
                    iOSPageField
                        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    iOSFullscreenIconButton
                }
                .padding(.vertical, 4)
                .frame(minHeight: 44, maxHeight: isAccessibilityType ? nil : 52)
            } else if isRegularWidth, let fold = foldAcrossControls {
                foldSplitControls(fold: fold)
            } else if isRegularWidth {
                // Regular width (iPad, large iPhone landscape): compact single row.
                HStack(alignment: .center, spacing: 16) {
                    readingModeButtonSelector(maxWidth: 560)
                    Spacer(minLength: 8)
                    iOSPageField
                    iOSFullscreenButton
                }
                .padding(.vertical, 8)
            } else {
                VStack(spacing: 10) {
                    readingModeButtonSelector()

                    HStack(spacing: 8) {
                        iOSPageField
                        Spacer(minLength: 0)
                    }

                    iOSFullscreenButton
                }
                .padding(.top, 10)
                .padding(.bottom, 8)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { controlsBarFrame = proxy.frame(in: .global) }
                    .onChange(of: proxy.frame(in: .global)) { _, frame in controlsBarFrame = frame }
            }
        )
    }

    /// Room kept clear on each side of the fold.
    private static let foldControlMargin: CGFloat = 8
    private static let controlsHorizontalPadding: CGFloat = 12

    /// The fold, when it runs through the control row; nil on every other display.
    private var foldAcrossControls: CGRect? {
        guard let foldDivision, controlsBarFrame.width > 0 else { return nil }
        let rowMinX = controlsBarFrame.minX + Self.controlsHorizontalPadding
        let rowMaxX = controlsBarFrame.maxX - Self.controlsHorizontalPadding
        return foldDivision.maxX > rowMinX && foldDivision.minX < rowMaxX ? foldDivision : nil
    }

    /// Fold displays: the control row splits into a group on each side of the fold so
    /// nothing tappable sits on it. The reading modes stay together on whichever side fits.
    private func foldSplitControls(fold: CGRect) -> some View {
        let margin = Self.foldControlMargin
        let leftWidth = max(0, fold.minX - margin - (controlsBarFrame.minX + Self.controlsHorizontalPadding))
        let modesOnLeft = leftWidth >= 300
        let pageFieldOnLeft = !modesOnLeft && leftWidth >= 120
        return HStack(alignment: .center, spacing: 0) {
            HStack(spacing: 12) {
                if modesOnLeft {
                    readingModeButtonSelector()
                } else if pageFieldOnLeft {
                    iOSPageField
                }
            }
            .frame(width: leftWidth, alignment: .leading)

            // The fold itself: nothing tappable here.
            Color.clear
                .frame(width: fold.width + margin * 2, height: 1)
                .accessibilityHidden(true)

            HStack(spacing: 12) {
                if modesOnLeft {
                    Spacer(minLength: 0)
                    iOSPageField
                    iOSFullscreenButton
                } else {
                    readingModeButtonSelector()
                    if !pageFieldOnLeft { iOSPageField }
                    iOSFullscreenIconButton
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.vertical, 8)
    }

    #endif

    private func readingModeButtonSelector(maxWidth: CGFloat = .infinity) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "閱讀模式"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                ForEach(ReadingMode.allCases) { mode in
                    let isSelected = readingMode == mode
                    Button {
                        selectReadingMode(mode)
                    } label: {
                        VStack(spacing: 7) {
                            readingModeSymbol(for: mode)
                                .font(.system(size: 20, weight: .semibold))

                            Text(mode.label)
                                .font(.system(.callout, weight: isSelected ? .semibold : .medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity, minHeight: 34)
                        }
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        .frame(maxWidth: .infinity, minHeight: 76)
                        .padding(.horizontal, 4)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.045),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(
                                    isSelected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.12),
                                    lineWidth: 1
                                )
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(mode.label)
                    .accessibilityHint(mode.description)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
    }

    @ViewBuilder
    private func readingModeSymbol(for mode: ReadingMode) -> some View {
        if mode.isBookMode {
            HStack(spacing: 2) {
                Image(systemName: "book.closed")
                Image(systemName: mode.isRTL ? "arrow.left" : "arrow.right")
                    .font(.system(size: 12, weight: .bold))
            }
        } else {
            Image(systemName: "doc.text")
        }
    }

    // MARK: - Shared reader container

    private var readerContainer: some View {
        ZStack {
            if let document {
                readerStack(document: document)
            } else {
                EmptyStateView(
                    historyManager: historyManager,
                    isLoading: isLoading,
                    onOpen: openFile,
                    onOpenRecent: { file in Task { await openRecent(file) } },
                    onRemoveRecent: { historyManager.removeFile(id: $0.id) },
                    onClearRecents: { historyManager.clearAll() }
                )
            }

            if isLoading, document != nil {
                LoadingOverlay(message: String(localized: "正在載入…"))
            }
        }
        .overlay(alignment: .topTrailing) {
            if isToolbarHidden {
                Button(action: toggleReaderChrome) {
                    Label(String(localized: "退出全螢幕閱讀"), systemImage: fullscreenIcon)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "退出全螢幕閱讀"))
                // Overlay content already sits inside the safe area; add only a small
                // inset from the top/trailing safe edges instead of a fixed symmetric 16pt.
                .padding(.top, 8)
                .padding(.trailing, 12)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .onDrop(of: [UTType.fileURL] + UTType.supportedDocumentTypes, isTargeted: nil) { providers in
            handleDrop(providers: providers)
        }
        #endif
        .focusable()
        .onKeyPress(.leftArrow) {
            goToPreviousPage()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            goToNextPage()
            return .handled
        }
        .onKeyPress(.space) {
            goToNextPage()
            return .handled
        }
        .onKeyPress(.escape) {
            if showSearch { closeSearch(); return .handled }
            if showSidebar { showSidebar = false; return .handled }
            return .ignored
        }
    }

    private func readerStack(document: PDFDocument) -> some View {
        VStack(spacing: 0) {
            ZStack {
                readerSurface(document: document)
                #if os(iOS)
                // The curl book rebuilds itself on mode changes (and defers that past a rotation);
                // only PDFView is recreated per mode.
                .id(usesPageCurl ? "curl" : "\(readingMode.rawValue)-\(isContinuous)-pdfview")
                #endif
                #if os(macOS)
                .simultaneousGesture(
                    TapGesture(count: 2)
                        .exclusively(before: TapGesture(count: 1))
                        .onEnded { result in
                            switch result {
                            case .first:
                                handleReaderDoubleTap()
                            case .second:
                                toggleReaderChrome()
                            }
                        }
                )
                #endif
                .compositingGroup()
                .overlay { AppearanceFilterOverlay(appearance: appearance) }
            }
            .contentShape(Rectangle())

            if showScrubber, !isToolbarHidden, !isScrubberInlineInControls {
                PageScrubber(currentPage: $currentPage, totalPages: totalPages, onSeek: goToPage)
            }
        }
    }

    #if os(iOS)
    /// Book page curl at fit-page zoom; PDFView for zoomed, continuous, or Reduce Motion.
    private var usesPageCurl: Bool {
        PageCurlLayout.usesPageCurl(isContinuous: isContinuous, zoom: currentZoom, reduceMotion: reduceMotion)
    }
    #endif

    @ViewBuilder
    private func readerSurface(document: PDFDocument) -> some View {
        #if os(iOS)
        if usesPageCurl {
            PageCurlReaderView(
                document: document,
                pageSource: pdfViewPageSource,
                readingMode: readingMode,
                currentPage: $currentPage,
                pageInputText: $pageInputText,
                zoomLevel: $currentZoom,
                appearance: appearance,
                pendingSelection: pendingSelection,
                onSelectionConsumed: { pendingSelection = nil },
                onSingleTap: toggleReaderChrome,
                onDoubleTap: handleReaderDoubleTap
            )
        } else {
            pdfKitSurface(document: document)
        }
        #else
        pdfKitSurface(document: document)
        #endif
    }

    private func pdfKitSurface(document: PDFDocument) -> some View {
        PDFKitView(
            document: document,
            pageSource: pdfViewPageSource,
            readingMode: $readingMode,
            isContinuous: $isContinuous,
            currentPage: $currentPage,
            pageInputText: $pageInputText,
            zoomLevel: $currentZoom,
            appearance: $appearance,
            pendingSelection: pendingSelection,
            onSelectionConsumed: { pendingSelection = nil },
            onPrevious: goToPreviousPage,
            onNext: goToNextPage,
            onSingleTap: toggleReaderChrome,
            onDoubleTap: handleReaderDoubleTap
        )
    }

    private var isScrubberInlineInControls: Bool {
        #if os(iOS)
        verticalSizeClass == .compact
        #else
        false
        #endif
    }

    private func handleReaderDoubleTap() {
        if readingMode.isBookMode && !isContinuous {
            goToNextPage()
        }
    }

    private func toggleReaderChrome() {
        withAnimation {
            isToolbarHidden.toggle()
            showScrubber.toggle()
        }
    }

    private func searchSheet(document: PDFDocument) -> some View {
        SearchPanel(
            document: document,
            query: $searchQuery,
            results: $searchResults,
            selectedResultIndex: $selectedResultIndex,
            isSearching: isSearching,
            searchProgress: searchProgress,
            searchPageCount: searchPageCount,
            onSelect: { selection in
                if let pageNumber = PDFSearchMatcher.pageNumber(for: selection, in: document) {
                    pendingSelection = selection
                    goToPage(pageNumber)
                } else {
                    pendingSelection = nil
                }
            },
            onQueryChanged: searchQueryDidChange,
            onSearch: { performSearch(in: document) }
        )
    }

    // MARK: - Toolbar building blocks

    private var pageNavigationControls: some View {
        HStack(spacing: 6) {
            Button(action: goToPreviousPage) {
                Image(systemName: "chevron.left")
            }
            .disabled(currentPage <= 1)
            .help(String(localized: "上一頁"))
            .accessibilityLabel(String(localized: "上一頁"))

            HStack(spacing: 4) {
                TextField(String(localized: "頁碼"), text: $pageInputText)
                    .frame(width: toolbarPageFieldWidth)
                    .multilineTextAlignment(.center)
                    #if os(macOS)
                    .textFieldStyle(.roundedBorder)
                    #endif
                    .onSubmit { submitPageInput() }

                Text("/")
                    .foregroundStyle(.secondary)
                Text("\(totalPages)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Button(action: goToNextPage) {
                Image(systemName: "chevron.right")
            }
            .disabled(currentPage >= totalPages)
            .help(String(localized: "下一頁"))
            .accessibilityLabel(String(localized: "下一頁"))
        }
    }

    private var continuousSelection: Binding<Bool> {
        Binding(
            get: { isContinuous },
            set: { selectContinuousMode($0) }
        )
    }

    private var fullscreenLabel: String {
        isToolbarHidden
            ? String(localized: "退出全螢幕閱讀")
            : String(localized: "全螢幕閱讀")
    }

    private var fullscreenIcon: String {
        isToolbarHidden ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
    }

    private var continuousToggle: some View {
        Toggle(isOn: continuousSelection) {
            Image(systemName: "rectangle.stack")
        }
        .toggleStyle(.button)
        .help(String(localized: "連續捲動"))
        .accessibilityLabel(String(localized: "連續捲動"))
    }

    private var appearanceMenu: some View {
        Menu {
            appearanceMenuContent
        } label: {
            Label(appearance.label, systemImage: appearance.icon)
        }
        .help(String(localized: "外觀"))
    }

    @ViewBuilder
    private var appearanceMenuContent: some View {
        ForEach(ReadingAppearance.allCases) { mode in
            Button {
                appearance = mode
            } label: {
                Label(mode.label, systemImage: mode.icon)
            }
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 4) {
            Button(action: zoomOut) {
                Image(systemName: "minus.magnifyingglass")
            }
            .help(String(localized: "縮小"))
            .accessibilityLabel(String(localized: "縮小"))

            Picker(String(localized: "縮放"), selection: $currentZoom) {
                ForEach(ZoomLevel.allCases) { level in
                    Text(level.displayName).tag(level)
                }
            }
            .frame(width: zoomPickerWidth)
            .help(String(localized: "縮放比例"))

            Button(action: zoomIn) {
                Image(systemName: "plus.magnifyingglass")
            }
            .help(String(localized: "放大"))
            .accessibilityLabel(String(localized: "放大"))
        }
    }

    @ViewBuilder
    private var readingModeMenuContent: some View {
        ForEach(ReadingMode.allCases) { mode in
            Button {
                selectReadingMode(mode)
            } label: {
                Label(mode.label, systemImage: mode.icon)
            }
        }
    }

    @ViewBuilder
    private var zoomMenuContent: some View {
        ForEach(ZoomLevel.allCases) { level in
            Button(level.displayName) { currentZoom = level }
        }
    }

    // MARK: - Navigation

    private func captureVisiblePage() {
        guard let document else { return }
        let visiblePage = pdfViewPageSource.currentPageNumber(in: document) ?? currentPage
        guard (1...document.pageCount).contains(visiblePage) else { return }
        pdfViewPageSource.protect(pageNumber: visiblePage, in: document)
        currentPage = visiblePage
        pageInputText = "\(visiblePage)"
    }

    private func selectReadingMode(_ mode: ReadingMode) {
        #if os(iOS)
        // Any explicit choice (even re-picking the current mode) pins it for this book.
        isModeUserPinned = true
        userModeBaseline = mode
        foldForcedSingleFrom = nil
        #endif
        guard mode != readingMode else { return }
        captureVisiblePage()
        readingMode = mode
    }

    #if os(iOS)
    /// Auto two-page: see `AutoSpreadPolicy`. Keeps the visible page.
    private func applyAutoSpread() {
        guard document != nil,
              let mode = AutoSpreadPolicy.mode(
                  readerWidth: readerWidth,
                  windowWidth: windowWidth,
                  isRegularWidth: horizontalSizeClass == .regular,
                  userPinnedMode: isModeUserPinned,
                  spreadPreference: userModeBaseline
              ),
              mode != readingMode else { return }
        captureVisiblePage()
        readingMode = mode
    }

    /// Fold displays: a spread owns the fold, so the library column yields; reopening
    /// the library yields the spread instead. See `FoldLayoutPolicy`. Keeps the visible page.
    private func applyFoldLayout(_ event: FoldLayoutPolicy.Event) {
        guard document != nil else { return }
        switch FoldLayoutPolicy.action(
            for: event,
            hasDivision: foldDivision != nil,
            isRegularWidth: horizontalSizeClass == .regular,
            mode: readingMode,
            sidebarVisible: iOSColumnVisibility != .detailOnly,
            userPinnedMode: isModeUserPinned,
            forcedSingleFrom: foldForcedSingleFrom
        ) {
        case .none:
            break
        case .collapseSidebar:
            iOSColumnVisibility = .detailOnly
        case .switchToSinglePage(let spread):
            foldForcedSingleFrom = spread
            if readingMode != .singlePage {
                captureVisiblePage()
                readingMode = .singlePage
            }
        case .restore(let spread):
            foldForcedSingleFrom = nil
            if readingMode != spread {
                captureVisiblePage()
                readingMode = spread
            }
        }
    }
    #endif

    private func selectContinuousMode(_ isContinuous: Bool) {
        guard isContinuous != self.isContinuous else { return }
        captureVisiblePage()
        self.isContinuous = isContinuous
    }

    private func goToPage(_ pageNumber: Int) {
        guard pageNumber >= 1, pageNumber <= totalPages else { return }
        if let document {
            pdfViewPageSource.clearPageProtection(in: document)
        }
        currentPage = pageNumber
        pageInputText = "\(pageNumber)"
    }

    private func goToPreviousPage() {
        if let target = readingMode.pageAfterTurn(from: currentPage, totalPages: totalPages, forward: false) {
            goToPage(target)
        }
    }

    private func goToNextPage() {
        if let target = readingMode.pageAfterTurn(from: currentPage, totalPages: totalPages, forward: true) {
            goToPage(target)
        }
    }

    private func submitPageInput() {
        if let pageNum = Int(pageInputText), (1...totalPages).contains(pageNum) {
            goToPage(pageNum)
        } else {
            pageInputText = "\(currentPage)"
        }
    }

    // MARK: - Zoom

    private func zoomIn() {
        let levels = ZoomLevel.percentageLevels
        if currentZoom == .fitPage || currentZoom == .fitWidth {
            currentZoom = .percent100
            return
        }
        if let idx = levels.firstIndex(of: currentZoom), idx < levels.count - 1 {
            currentZoom = levels[idx + 1]
        }
    }

    private func zoomOut() {
        let levels = ZoomLevel.percentageLevels
        if currentZoom == .fitPage || currentZoom == .fitWidth {
            currentZoom = .percent100
            return
        }
        if let idx = levels.firstIndex(of: currentZoom), idx > 0 {
            currentZoom = levels[idx - 1]
        }
    }

    // MARK: - Search

    private func performSearch(in document: PDFDocument) {
        cancelSearch()
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            searchResults = []
            return
        }

        searchResults = []
        selectedResultIndex = 0
        pendingSelection = nil
        searchProgress = 0
        searchPageCount = document.pageCount
        isSearching = true

        // Keep PDFKit on the main actor, but search one page at a time and yield between
        // pages so large documents don't monopolize the UI for one full-document call.
        searchTask = Task { @MainActor in
            var selections: [PDFSelection] = []
            let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

            for pageIndex in 0..<document.pageCount {
                guard !Task.isCancelled,
                      self.document === document,
                      self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == q
                else { return }

                if let page = document.page(at: pageIndex), let pageString = page.string {
                    let matchRanges = PDFSearchMatcher.matchRanges(of: q, in: pageString, options: options)
                    for match in matchRanges {
                        if let selection = page.selection(for: match),
                           let firstPage = selection.pages.first,
                           (!(selection.string ?? "").isEmpty || !selection.bounds(for: firstPage).isEmpty) {
                            selections.append(selection)
                        }
                    }
                }

                if (pageIndex + 1).isMultiple(of: 8) || pageIndex + 1 == document.pageCount {
                    searchProgress = pageIndex + 1
                }
                await Task.yield()
            }

            guard !Task.isCancelled,
                  self.document === document,
                  searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == q
            else { return }
            searchResults = selections
            selectedResultIndex = 0
            isSearching = false
            if let first = selections.first,
               let pageNumber = PDFSearchMatcher.pageNumber(for: first, in: document) {
                pendingSelection = first
                goToPage(pageNumber)
            }
            searchTask = nil
        }
    }

    private func searchQueryDidChange() {
        cancelSearch()
        searchResults = []
        selectedResultIndex = 0
        pendingSelection = nil
    }

    private func closeSearch() {
        cancelSearch()
        showSearch = false
    }

    private func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
        searchProgress = 0
        searchPageCount = 0
    }

    // MARK: - File open / load

    private func openFile() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = UTType.supportedDocumentTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            Task { await loadPDF(from: url) }
        }
        #elseif os(iOS)
        isFilePickerPresented = true
        #endif
    }

    private func openRecent(_ file: RecentFile) async {
        let requestID = UUID()
        activeLoadRequest = requestID
        isLoading = true
        defer {
            if activeLoadRequest == requestID {
                isLoading = false
                activeLoadRequest = nil
            }
        }
        do {
            let loaded = try await PDFDocumentLoader.load(recent: file)
            guard activeLoadRequest == requestID else {
                SecurityScopedURLResolver.stopAccess(loaded.url)
                return
            }
            replaceCurrentDocument(with: loaded, restoring: file)
        } catch {
            guard activeLoadRequest == requestID else { return }
            presentError(error)
            if let pdfError = error as? PDFError, case .fileNotFound = pdfError {
                historyManager.removeFile(id: file.id)
            }
        }
    }

    private func loadPDF(from url: URL, existingBookmark: Data? = nil) async {
        let requestID = UUID()
        activeLoadRequest = requestID
        isLoading = true
        defer {
            if activeLoadRequest == requestID {
                isLoading = false
                activeLoadRequest = nil
            }
        }

        do {
            let loaded = try await PDFDocumentLoader.load(from: url, existingBookmark: existingBookmark)
            guard activeLoadRequest == requestID else {
                SecurityScopedURLResolver.stopAccess(loaded.url)
                return
            }
            let saved = historyManager.getProgress(id: loaded.fileID, matching: loaded.url)
            replaceCurrentDocument(with: loaded, restoring: saved)
        } catch {
            guard activeLoadRequest == requestID else { return }
            presentError(error)
        }
    }

    private func replaceCurrentDocument(with loaded: LoadedPDF, restoring progress: RecentFile?) {
        cancelSearch()
        searchResults = []
        selectedResultIndex = 0
        pendingSelection = nil
        saveTask?.cancel()
        saveCurrentProgress()
        if let previousDocument = document {
            pdfViewPageSource.clearPageProtection(in: previousDocument)
        }

        let previousScopedURL = activeSecurityScopedURL
        activeSecurityScopedURL = loaded.url
        applyLoaded(loaded, restoring: progress)
        if let previousScopedURL {
            SecurityScopedURLResolver.stopAccess(previousScopedURL)
        }
    }

    private func applyLoaded(_ loaded: LoadedPDF, restoring progress: RecentFile?) {
        document = loaded.document
        currentFileURL = loaded.url
        currentFileName = loaded.fileName
        currentFileID = loaded.fileID
        currentBookmark = loaded.bookmarkData
        currentBookID = loaded.bookID
        ReadingProgressStore.shared.activeBookID = loaded.bookID
        lastLocalPageChangeTimestamp = nil
        totalPages = loaded.document.pageCount

        let syncedPage: Int? = loaded.bookID
            .flatMap { ReadingProgressStore.shared.pageIndex(for: $0) }
            .map { min(max($0 + 1, 1), totalPages) }

        let restoredPage: Int
        if let progress {
            if let mode = ReadingMode(rawValue: progress.readingMode) {
                readingMode = mode
            }
            isContinuous = progress.isContinuous
            if let app = ReadingAppearance(rawValue: progress.appearance) {
                appearance = app
            }
            currentZoom = ZoomLevel(rawValue: progress.zoomLevel) ?? .fitPage
            restoredPage = syncedPage ?? min(max(progress.currentPage, 1), totalPages)
        } else {
            readingMode = .singlePage
            isContinuous = false
            appearance = .automatic
            currentZoom = .fitPage
            restoredPage = syncedPage ?? 1
        }
        applyProgrammaticPageChange(restoredPage, in: loaded.document)

        let entry = RecentFile(
            path: loaded.url.path,
            name: loaded.fileName,
            currentPage: currentPage,
            totalPages: totalPages,
            readingMode: readingMode,
            isContinuous: isContinuous,
            appearance: appearance,
            zoomLevel: currentZoom,
            bookmarkData: loaded.bookmarkData,
            id: loaded.fileID
        )
        historyManager.addRecentFile(entry)

        isToolbarHidden = false
        showScrubber = true
        #if os(iOS)
        isModeUserPinned = false
        userModeBaseline = readingMode
        foldForcedSingleFrom = nil
        preferredCompactColumn = .detail
        applyAutoSpread()
        applyFoldLayout(.layoutChanged)
        #endif
    }

    private func presentError(_ error: Error) {
        if let pdfError = error as? PDFError {
            errorMessage = pdfError.errorDescription
        } else if let comicError = error as? ComicArchiveError {
            errorMessage = comicError.errorDescription
        } else {
            errorMessage = error.localizedDescription
        }
        showError = true
    }

    private func releaseActiveSecurityScopedURL() {
        guard let url = activeSecurityScopedURL else { return }
        activeSecurityScopedURL = nil
        SecurityScopedURLResolver.stopAccess(url)
    }

    private func applyProgrammaticPageChange(_ pageNumber: Int, in document: PDFDocument) {
        guard pageNumber >= 1, pageNumber <= document.pageCount else { return }
        pdfViewPageSource.clearPageProtection(in: document)
        progressSaveGuard.suppress(targetPage: pageNumber, currentPage: currentPage)
        currentPage = pageNumber
        pageInputText = "\(pageNumber)"
    }

    private func handleExternalProgressUpdate(_ notification: Notification) {
        guard let bookID = currentBookID,
              let document,
              totalPages > 0,
              let changedBookIDs = notification.userInfo?[ReadingProgressStore.changedBookIDsUserInfoKey] as? Set<String>,
              changedBookIDs.contains(bookID),
              let remoteEntry = ReadingProgressStore.shared.entry(for: bookID)
        else { return }

        if let lastLocalTimestamp = lastLocalPageChangeTimestamp,
           remoteEntry.updatedAt <= lastLocalTimestamp {
            return
        }

        let targetPage = min(max(remoteEntry.pageIndex + 1, 1), totalPages)
        guard targetPage != currentPage else { return }

        applyProgrammaticPageChange(targetPage, in: document)
    }

    // MARK: - Progress

    private func scheduleSaveProgress() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            saveCurrentProgress()
        }
    }

    private func saveCurrentProgress() {
        guard let id = currentFileID else { return }
        historyManager.updateProgress(
            id: id,
            currentPage: currentPage,
            totalPages: totalPages,
            readingMode: persistedReadingMode,
            isContinuous: isContinuous,
            appearance: appearance,
            zoomLevel: currentZoom
        )
    }

    /// iOS saves the book's own mode, not a layout picked by auto spread.
    private var persistedReadingMode: ReadingMode {
        #if os(iOS)
        userModeBaseline
        #else
        readingMode
        #endif
    }

    // MARK: - Drag & drop (macOS)

    #if os(macOS)
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }

        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL? = {
                    if let data = item as? Data {
                        return URL(dataRepresentation: data, relativeTo: nil)
                    }
                    if let url = item as? URL { return url }
                    if let str = item as? String { return URL(fileURLWithPath: str) }
                    return nil
                }()
                guard let url, ComicFileFormat.isSupportedDocument(url: url) else { return }
                Task { @MainActor in
                    await loadPDF(from: url)
                }
            }
            return true
        }
        return false
    }
    #endif
}

// MARK: - Open URL helper (cross-platform)

private struct OpenURLModifier: ViewModifier {
    let handler: (URL) -> Void

    func body(content: Content) -> some View {
        content.onOpenURL { url in
            handler(url)
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}

#if os(iOS)
private extension View {
    /// Reports this view's laid-out width (iOS 17 compatible; no onGeometryChange).
    func onGeometryWidthChange(_ action: @escaping (CGFloat) -> Void) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { action(proxy.size.width) }
                    .onChange(of: proxy.size.width) { _, width in action(width) }
            }
        )
    }
}
#endif

#if os(iOS)
/// Reports the display's vertical fold (a reserved region of kind `.division`, iOS 27.1+)
/// in global coordinates. Inactive regions count too: open and half-folded postures look
/// the same to the app. Always nil before iOS 27.1 and on displays without a fold.
private struct FoldDivisionReader: ViewModifier {
    let onChange: (CGRect?) -> Void

    func body(content: Content) -> some View {
        content.background(
            GeometryReader { proxy in
                let fold = Self.division(in: proxy)
                Color.clear
                    .onAppear { onChange(fold) }
                    .onChange(of: fold) { _, newFold in onChange(newFold) }
            }
        )
    }

    private static func division(in proxy: GeometryProxy) -> CGRect? {
        guard #available(iOS 27.1, *) else { return nil }
        let origin = proxy.frame(in: .global).origin
        return proxy.reservedRegions(kind: .division, options: .includeInactive)
            .map(\.frame)
            .first { $0.height > $0.width && $0.width > 0 }?
            .offsetBy(dx: origin.x, dy: origin.y)
    }
}

/// iPhone Duo's narrow cover screen makes iOS 27.1+ stack trailing nav-bar items into a
/// vertical column that collides with the status bar; keep the reader's bar horizontal.
private struct HorizontalReaderToolbar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.toolbarVerticalBehavior(.disabled)
        } else {
            content
        }
    }
}
#endif
