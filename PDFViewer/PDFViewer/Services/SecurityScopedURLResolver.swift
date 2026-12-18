import Foundation

/// Thread-safe, reference-counted tracker for security-scoped URL acquisitions.
final class SecurityScopedAccessTracker: @unchecked Sendable {
    private struct ActiveEntry {
        let scopedURL: URL
        var count: Int
    }

    /// One-shot token representing an active access acquisition. Calling `release()`
    /// more than once is a safe no-op and never decrements another holder's refcount.
    final class Handle: @unchecked Sendable {
        private let tracker: SecurityScopedAccessTracker
        private let url: URL
        private let lock = NSLock()
        private var isReleased: Bool

        fileprivate init(tracker: SecurityScopedAccessTracker, url: URL, initiallyReleased: Bool = false) {
            self.tracker = tracker
            self.url = url
            self.isReleased = initiallyReleased
        }

        func release() {
            lock.lock()
            let shouldRelease = !isReleased
            isReleased = true
            lock.unlock()

            if shouldRelease {
                tracker.stopAccess(url)
            }
        }
    }

    private let startScope: @Sendable (URL) -> Bool
    private let stopScope: @Sendable (URL) -> Void
    private let isReadable: @Sendable (String) -> Bool
    private let lock = NSLock()
    private var activeURLs: [URL: ActiveEntry] = [:]

    init(
        startScope: @escaping @Sendable (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
        stopScope: @escaping @Sendable (URL) -> Void = { $0.stopAccessingSecurityScopedResource() },
        isReadable: @escaping @Sendable (String) -> Bool = { FileManager.default.isReadableFile(atPath: $0) }
    ) {
        self.startScope = startScope
        self.stopScope = stopScope
        self.isReadable = isReadable
    }

    @discardableResult
    func startAccess(_ url: URL) -> Bool {
        acquire(url) != nil
    }

    func acquireHandle(_ url: URL) -> Handle? {
        guard let didAcquireScope = acquire(url) else {
            return nil
        }
        return Handle(tracker: self, url: url, initiallyReleased: !didAcquireScope)
    }

    func stopAccess(_ url: URL) {
        let standard = canonicalKey(for: url)
        var urlToStop: URL?

        lock.lock()
        if let existing = activeURLs[standard] {
            if existing.count > 1 {
                activeURLs[standard] = ActiveEntry(scopedURL: existing.scopedURL, count: existing.count - 1)
            } else {
                activeURLs.removeValue(forKey: standard)
                urlToStop = existing.scopedURL
            }
        }
        lock.unlock()

        if let urlToStop {
            stopScope(urlToStop)
        }
    }

    func stopAll() {
        lock.lock()
        let entries = Array(activeURLs.values)
        activeURLs.removeAll()
        lock.unlock()

        for entry in entries {
            stopScope(entry.scopedURL)
        }
    }

    func activeRefCount(for url: URL) -> Int {
        let standard = canonicalKey(for: url)
        lock.lock()
        let count = activeURLs[standard]?.count ?? 0
        lock.unlock()
        return count
    }

    /// Returns `true` if a security scope is tracked, `false` if non-scoped but readable,
    /// or `nil` if the URL cannot be accessed.
    private func acquire(_ url: URL) -> Bool? {
        let standard = canonicalKey(for: url)

        lock.lock()
        if let existing = activeURLs[standard] {
            activeURLs[standard] = ActiveEntry(scopedURL: existing.scopedURL, count: existing.count + 1)
            lock.unlock()
            return true
        }
        lock.unlock()

        let ok = startScope(url)
        if ok {
            var shouldStopRedundantStart = false
            lock.lock()
            if let existing = activeURLs[standard] {
                activeURLs[standard] = ActiveEntry(scopedURL: existing.scopedURL, count: existing.count + 1)
                shouldStopRedundantStart = true
            } else {
                activeURLs[standard] = ActiveEntry(scopedURL: url, count: 1)
            }
            lock.unlock()

            if shouldStopRedundantStart {
                stopScope(url)
            }
            return true
        }

        // For non-scoped URLs (e.g. app container copies), startAccess returns false but path is still valid.
        return isReadable(url.path) ? false : nil
    }

    private func canonicalKey(for url: URL) -> URL {
        url.standardizedFileURL
    }
}

/// Creates and resolves security-scoped bookmarks for sandboxed file access.
enum SecurityScopedURLResolver {
    private static let tracker = SecurityScopedAccessTracker()

    static func makeBookmark(for url: URL) -> Data? {
        let handle = tracker.acquireHandle(url)
        defer { handle?.release() }

        #if os(macOS)
        return try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #else
        return try? url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #endif
    }

    /// Resolve a recent file to an accessible URL. Caller must call `stopAccess` when done
    /// if they only need a short-lived open. For long-lived document sessions use `startAccess`
    /// and keep the URL until the document is closed.
    static func resolve(file: RecentFile) -> URL? {
        if let data = file.bookmarkData {
            return resolveBookmark(data)
        }

        let url = URL(fileURLWithPath: file.path)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return startAccess(url) ? url : nil
    }

    static func resolveBookmark(_ data: Data) -> URL? {
        var isStale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif

        do {
            let url = try URL(
                resolvingBookmarkData: data,
                options: options,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            guard startAccess(url) else { return nil }
            return url
        } catch {
            return nil
        }
    }

    @discardableResult
    static func startAccess(_ url: URL) -> Bool {
        tracker.startAccess(url)
    }

    static func acquireHandle(_ url: URL) -> SecurityScopedAccessTracker.Handle? {
        tracker.acquireHandle(url)
    }

    static func stopAccess(_ url: URL) {
        tracker.stopAccess(url)
    }

    static func stopAll() {
        tracker.stopAll()
    }
}
