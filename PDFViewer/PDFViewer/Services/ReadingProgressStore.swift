import Foundation

protocol KeyValueCloudStore: AnyObject {
    func object(forKey aKey: String) -> Any?
    func set(_ anObject: Any?, forKey aKey: String)
    func removeObject(forKey aKey: String)
    var dictionaryRepresentation: [String: Any] { get }
    @discardableResult func synchronize() -> Bool
}

extension NSUbiquitousKeyValueStore: KeyValueCloudStore {}

/// Suppresses `ReadingProgressStore` write-back for programmatic page changes
/// (initial document restore or applying an external iCloud update) without
/// swallowing subsequent user-initiated page turns.
struct ReadingProgressSaveGuard: Equatable {
    private(set) var suppressedPage: Int?

    /// Arm suppression only when `targetPage != currentPage` (since SwiftUI's
    /// `onChange(of: currentPage)` will not fire if the page value is unchanged).
    mutating func suppress(targetPage: Int, currentPage: Int) {
        suppressedPage = (targetPage != currentPage) ? targetPage : nil
    }

    /// Returns `true` if `newPage` should be recorded to `ReadingProgressStore`,
    /// or `false` if this change matches the pending programmatic page change.
    /// Always clears any pending suppression so subsequent user turns record normally.
    mutating func shouldRecord(newPage: Int) -> Bool {
        defer { suppressedPage = nil }
        return suppressedPage != newPage
    }

    mutating func reset() {
        suppressedPage = nil
    }
}

@MainActor
final class ReadingProgressStore {
    struct Entry: Codable, Equatable, Sendable {
        var pageIndex: Int
        var updatedAt: Double
    }

    static let shared = ReadingProgressStore(
        cloud: NSUbiquitousKeyValueStore.default,
        defaults: .standard
    )

    static let localStorageKey = "readingProgress_v1"
    static let cloudKeyPrefix = "p."
    static let progressDidChangeExternallyNotification = Notification.Name("ReadingProgressStore.progressDidChangeExternally")
    static let changedBookIDsUserInfoKey = "changedBookIDs"

    /// Currently open book ID in the active reader; spared during quota eviction when other entries exist.
    var activeBookID: String?

    private let cloud: KeyValueCloudStore
    private let defaults: UserDefaults
    private let now: () -> Date
    private let notificationCenter: NotificationCenter
    private let cloudWriteDelay: Duration
    private let maxEntries: Int
    private let pruneTarget: Int

    private var entries: [String: Entry] = [:]
    private var pendingCloudWrites: Set<String> = []
    private var pendingCloudRemovals: Set<String> = []
    private var syncedBookIDs: Set<String> = []
    private nonisolated(unsafe) var debounceTask: Task<Void, Never>?
    private nonisolated(unsafe) var externalChangeObserver: NSObjectProtocol?

    init(
        cloud: KeyValueCloudStore,
        defaults: UserDefaults,
        now: @escaping () -> Date = Date.init,
        notificationCenter: NotificationCenter = .default,
        cloudWriteDelay: Duration = .seconds(2),
        maxEntries: Int = 900,
        pruneTarget: Int = 800
    ) {
        self.cloud = cloud
        self.defaults = defaults
        self.now = now
        self.notificationCenter = notificationCenter
        self.cloudWriteDelay = cloudWriteDelay
        self.maxEntries = max(1, maxEntries)
        self.pruneTarget = max(0, min(pruneTarget, self.maxEntries))
        loadLocal()
    }

    deinit {
        debounceTask?.cancel()
        if let observer = externalChangeObserver {
            notificationCenter.removeObserver(observer)
        }
    }

    func pageIndex(for bookID: String) -> Int? {
        entries[bookID]?.pageIndex
    }

    func entry(for bookID: String) -> Entry? {
        entries[bookID]
    }

    func record(pageIndex: Int, for bookID: String) {
        guard pageIndex >= 0, !bookID.isEmpty else { return }

        if entries[bookID]?.pageIndex == pageIndex {
            return
        }

        entries[bookID] = Entry(
            pageIndex: pageIndex,
            updatedAt: now().timeIntervalSince1970
        )
        pendingCloudRemovals.remove(bookID)
        pendingCloudWrites.insert(bookID)

        _ = pruneLocal(limit: maxEntries, target: pruneTarget, pruneCloudNow: false)
        saveLocal()
        scheduleCloudWrite()
    }

    func flush() {
        debounceTask?.cancel()
        debounceTask = nil

        guard !pendingCloudWrites.isEmpty || !pendingCloudRemovals.isEmpty else {
            return
        }

        for bookID in pendingCloudRemovals {
            cloud.removeObject(forKey: Self.cloudKey(for: bookID))
            syncedBookIDs.remove(bookID)
        }
        pendingCloudRemovals.removeAll()

        for bookID in pendingCloudWrites {
            if let entry = entries[bookID] {
                cloud.set(Self.encodeCloudValue(entry), forKey: Self.cloudKey(for: bookID))
                syncedBookIDs.insert(bookID)
            }
        }
        pendingCloudWrites.removeAll()

        let prunedCloud = pruneCloud(limit: maxEntries, target: pruneTarget)
        if prunedCloud.localChanged {
            saveLocal()
        }
        _ = cloud.synchronize()
    }

    func start() {
        if externalChangeObserver == nil {
            externalChangeObserver = notificationCenter.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: cloud,
                queue: nil
            ) { [weak self] notification in
                let userInfo = notification.userInfo
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleExternalChange(userInfo: userInfo)
                    }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.handleExternalChange(userInfo: userInfo)
                        }
                    }
                }
            }
        }

        _ = cloud.synchronize()
        mergeAll()
    }

    func mergeAll() {
        let dict = cloud.dictionaryRepresentation
        var localChanged = false
        var cloudNeedsPush = false
        var seenBookIDs = Set<String>()
        var externallyUpdatedBookIDs = Set<String>()

        for (key, rawValue) in dict where key.hasPrefix(Self.cloudKeyPrefix) {
            let bookID = String(key.dropFirst(Self.cloudKeyPrefix.count))
            guard !bookID.isEmpty else { continue }
            seenBookIDs.insert(bookID)
            mergeSingle(
                bookID: bookID,
                cloudRawValue: rawValue,
                localChanged: &localChanged,
                cloudNeedsPush: &cloudNeedsPush,
                externallyUpdatedBookIDs: &externallyUpdatedBookIDs
            )
        }

        for bookID in Array(entries.keys) where !seenBookIDs.contains(bookID) {
            if pendingCloudRemovals.contains(bookID) {
                continue
            }
            if syncedBookIDs.contains(bookID) && !pendingCloudWrites.contains(bookID) {
                entries.removeValue(forKey: bookID)
                syncedBookIDs.remove(bookID)
                localChanged = true
                continue
            }
            pendingCloudWrites.insert(bookID)
            cloudNeedsPush = true
        }

        let pruned = prune(limit: maxEntries, target: pruneTarget, pruneCloudNow: true)

        if localChanged || pruned.localChanged {
            saveLocal()
        }
        if cloudNeedsPush {
            scheduleCloudWrite()
        }
        if pruned.cloudChanged {
            _ = cloud.synchronize()
        }
        postExternalChangeIfNeeded(externallyUpdatedBookIDs)
    }

    func handleExternalChange(userInfo: [AnyHashable: Any]?) {
        guard let userInfo else { return }

        let reason = (userInfo[NSUbiquitousKeyValueStoreChangeReasonKey] as? NSNumber)?.intValue
            ?? (userInfo[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int)

        if reason == NSUbiquitousKeyValueStoreQuotaViolationChange {
            evictForQuotaViolation()
            return
        }

        let changedKeys = userInfo[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]

        if reason == NSUbiquitousKeyValueStoreAccountChange {
            syncedBookIDs.removeAll()
            if let changedKeys {
                applyExternalDeletions(from: changedKeys)
            }
            mergeAll()
            return
        }

        if reason == NSUbiquitousKeyValueStoreInitialSyncChange {
            if let changedKeys {
                applyExternalDeletions(from: changedKeys)
            }
            mergeAll()
            return
        }

        guard let changedKeys else {
            return
        }

        var localChanged = false
        var cloudNeedsPush = false
        var externallyUpdatedBookIDs = Set<String>()

        for key in changedKeys where key.hasPrefix(Self.cloudKeyPrefix) {
            let bookID = String(key.dropFirst(Self.cloudKeyPrefix.count))
            guard !bookID.isEmpty else {
                continue
            }
            if let rawValue = cloud.object(forKey: key) {
                mergeSingle(
                    bookID: bookID,
                    cloudRawValue: rawValue,
                    localChanged: &localChanged,
                    cloudNeedsPush: &cloudNeedsPush,
                    externallyUpdatedBookIDs: &externallyUpdatedBookIDs
                )
            } else {
                if entries.removeValue(forKey: bookID) != nil {
                    localChanged = true
                }
                pendingCloudWrites.remove(bookID)
                pendingCloudRemovals.remove(bookID)
                syncedBookIDs.remove(bookID)
            }
        }

        let pruned = prune(limit: maxEntries, target: pruneTarget, pruneCloudNow: true)

        if localChanged || pruned.localChanged {
            saveLocal()
        }
        if cloudNeedsPush {
            scheduleCloudWrite()
        }
        if pruned.cloudChanged {
            _ = cloud.synchronize()
        }
        postExternalChangeIfNeeded(externallyUpdatedBookIDs)
    }

    // MARK: - Merge & prune helpers

    private func mergeSingle(
        bookID: String,
        cloudRawValue: Any,
        localChanged: inout Bool,
        cloudNeedsPush: inout Bool,
        externallyUpdatedBookIDs: inout Set<String>
    ) {
        guard let cloudEntry = Self.decodeCloudValue(cloudRawValue) else {
            return
        }
        syncedBookIDs.insert(bookID)

        if let localEntry = entries[bookID] {
            let cloudMillis = Self.toMillis(cloudEntry.updatedAt)
            let localMillis = Self.toMillis(localEntry.updatedAt)

            if cloudMillis > localMillis {
                entries[bookID] = cloudEntry
                pendingCloudWrites.remove(bookID)
                pendingCloudRemovals.remove(bookID)
                localChanged = true
                externallyUpdatedBookIDs.insert(bookID)
            } else if localMillis > cloudMillis {
                pendingCloudRemovals.remove(bookID)
                pendingCloudWrites.insert(bookID)
                cloudNeedsPush = true
            }
        } else {
            entries[bookID] = cloudEntry
            pendingCloudWrites.remove(bookID)
            pendingCloudRemovals.remove(bookID)
            localChanged = true
            externallyUpdatedBookIDs.insert(bookID)
        }
    }

    private func postExternalChangeIfNeeded(_ bookIDs: Set<String>) {
        let surviving = bookIDs.filter { entries[$0] != nil }
        guard !surviving.isEmpty else { return }
        notificationCenter.post(
            name: Self.progressDidChangeExternallyNotification,
            object: self,
            userInfo: [Self.changedBookIDsUserInfoKey: surviving]
        )
    }

    private func applyExternalDeletions(from changedKeys: [String]) {
        var localChanged = false
        for key in changedKeys where key.hasPrefix(Self.cloudKeyPrefix) {
            let bookID = String(key.dropFirst(Self.cloudKeyPrefix.count))
            guard !bookID.isEmpty, cloud.object(forKey: key) == nil else { continue }
            if entries.removeValue(forKey: bookID) != nil {
                localChanged = true
            }
            pendingCloudWrites.remove(bookID)
            pendingCloudRemovals.remove(bookID)
            syncedBookIDs.remove(bookID)
        }
        if localChanged {
            saveLocal()
        }
    }

    private func evictForQuotaViolation() {
        var candidatesByBookID: [String: Double] = [:]
        for (bookID, entry) in entries {
            candidatesByBookID[bookID] = entry.updatedAt
        }
        for (key, value) in cloud.dictionaryRepresentation where key.hasPrefix(Self.cloudKeyPrefix) {
            let bookID = String(key.dropFirst(Self.cloudKeyPrefix.count))
            guard !bookID.isEmpty else { continue }
            let cloudUpdatedAt = Self.decodeCloudValue(value)?.updatedAt ?? -Double.infinity
            if let existing = candidatesByBookID[bookID] {
                candidatesByBookID[bookID] = max(existing, cloudUpdatedAt)
            } else {
                candidatesByBookID[bookID] = cloudUpdatedAt
            }
        }

        let totalCount = candidatesByBookID.count
        guard totalCount > 0 else { return }

        let quotaBatchCount = max(1, Int((Double(totalCount) * 0.2).rounded(.up)))
        let overTargetCount = max(0, totalCount - pruneTarget)
        let desiredRemoveCount = max(overTargetCount, quotaBatchCount)

        let sorted = candidatesByBookID.sorted { lhs, rhs in
            let lhsIsActive = (lhs.key == activeBookID)
            let rhsIsActive = (rhs.key == activeBookID)
            if lhsIsActive != rhsIsActive {
                return !lhsIsActive
            }
            if lhs.value != rhs.value {
                return lhs.value < rhs.value
            }
            return lhs.key < rhs.key
        }

        let nonActiveCount = sorted.reduce(into: 0) { count, item in
            if item.key != activeBookID {
                count += 1
            }
        }
        let removeCount = nonActiveCount > 0 ? min(desiredRemoveCount, nonActiveCount) : 1

        var localChanged = false
        var cloudChanged = false

        for (bookID, _) in sorted.prefix(removeCount) {
            if entries.removeValue(forKey: bookID) != nil {
                localChanged = true
            }
            let cloudKey = Self.cloudKey(for: bookID)
            if cloud.object(forKey: cloudKey) != nil {
                cloud.removeObject(forKey: cloudKey)
                cloudChanged = true
            }
            pendingCloudWrites.remove(bookID)
            pendingCloudRemovals.remove(bookID)
            syncedBookIDs.remove(bookID)
        }

        if localChanged {
            saveLocal()
        }
        if cloudChanged {
            _ = cloud.synchronize()
        }
    }

    private func prune(limit: Int, target: Int, pruneCloudNow: Bool) -> (localChanged: Bool, cloudChanged: Bool) {
        let localResult = pruneLocal(limit: limit, target: target, pruneCloudNow: pruneCloudNow)
        let cloudResult = pruneCloudNow ? pruneCloud(limit: limit, target: target) : (localChanged: false, cloudChanged: false)
        return (
            localChanged: localResult.localChanged || cloudResult.localChanged,
            cloudChanged: localResult.cloudChanged || cloudResult.cloudChanged
        )
    }

    @discardableResult
    private func pruneLocal(limit: Int, target: Int, pruneCloudNow: Bool) -> (localChanged: Bool, cloudChanged: Bool) {
        guard entries.count > limit else { return (false, false) }

        let removeCount = entries.count - target
        guard removeCount > 0 else { return (false, false) }

        let sorted = entries.sorted { lhs, rhs in
            let lhsIsActive = (lhs.key == activeBookID)
            let rhsIsActive = (rhs.key == activeBookID)
            if lhsIsActive != rhsIsActive {
                return !lhsIsActive
            }
            if lhs.value.updatedAt != rhs.value.updatedAt {
                return lhs.value.updatedAt < rhs.value.updatedAt
            }
            return lhs.key < rhs.key
        }

        var cloudChanged = false
        for (bookID, _) in sorted.prefix(removeCount) {
            entries.removeValue(forKey: bookID)
            pendingCloudWrites.remove(bookID)
            if pruneCloudNow {
                let cloudKey = Self.cloudKey(for: bookID)
                if cloud.object(forKey: cloudKey) != nil {
                    cloud.removeObject(forKey: cloudKey)
                    cloudChanged = true
                }
                pendingCloudRemovals.remove(bookID)
                syncedBookIDs.remove(bookID)
            } else {
                pendingCloudRemovals.insert(bookID)
            }
        }

        return (true, cloudChanged)
    }

    @discardableResult
    private func pruneCloud(limit: Int, target: Int) -> (localChanged: Bool, cloudChanged: Bool) {
        let cloudKeys = cloud.dictionaryRepresentation.compactMap { key, value -> (key: String, bookID: String, updatedAt: Double)? in
            guard key.hasPrefix(Self.cloudKeyPrefix) else { return nil }
            let bookID = String(key.dropFirst(Self.cloudKeyPrefix.count))
            let decoded = Self.decodeCloudValue(value)
            return (key, bookID, decoded?.updatedAt ?? -Double.infinity)
        }

        guard cloudKeys.count > limit else { return (false, false) }

        let removeCount = cloudKeys.count - target
        guard removeCount > 0 else { return (false, false) }

        let sorted = cloudKeys.sorted { lhs, rhs in
            let lhsIsActive = (lhs.bookID == activeBookID)
            let rhsIsActive = (rhs.bookID == activeBookID)
            if lhsIsActive != rhsIsActive {
                return !lhsIsActive
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt < rhs.updatedAt
            }
            return lhs.key < rhs.key
        }

        var localChanged = false
        var cloudChanged = false
        for item in sorted.prefix(removeCount) {
            cloud.removeObject(forKey: item.key)
            cloudChanged = true
            if entries.removeValue(forKey: item.bookID) != nil {
                localChanged = true
            }
            pendingCloudWrites.remove(item.bookID)
            pendingCloudRemovals.remove(item.bookID)
            syncedBookIDs.remove(item.bookID)
        }
        return (localChanged, cloudChanged)
    }

    // MARK: - Debounce & persistence

    private func scheduleCloudWrite() {
        debounceTask?.cancel()
        let delay = cloudWriteDelay
        debounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private func loadLocal() {
        guard let data = defaults.data(forKey: Self.localStorageKey),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        else {
            entries = [:]
            return
        }
        entries = decoded
    }

    private func saveLocal() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.localStorageKey)
    }

    // MARK: - Cloud encoding / decoding

    private static func cloudKey(for bookID: String) -> String {
        cloudKeyPrefix + bookID
    }

    private static func toMillis(_ timeInterval: Double) -> Int64 {
        Int64((timeInterval * 1000.0).rounded())
    }

    private static func encodeCloudValue(_ entry: Entry) -> [NSNumber] {
        [
            NSNumber(value: Int64(entry.pageIndex)),
            NSNumber(value: toMillis(entry.updatedAt))
        ]
    }

    private static func decodeCloudValue(_ raw: Any) -> Entry? {
        if let array = raw as? [Any] {
            guard array.count == 2,
                  let page64 = extractInt64(array[0]),
                  let millis = extractInt64(array[1]),
                  page64 >= 0,
                  millis >= 0,
                  let pageIndex = Int(exactly: page64)
            else {
                return nil
            }
            return Entry(pageIndex: pageIndex, updatedAt: Double(millis) / 1000.0)
        }

        if let page64 = extractInt64(raw),
           page64 >= 0,
           let pageIndex = Int(exactly: page64) {
            return Entry(pageIndex: pageIndex, updatedAt: 0)
        }

        return nil
    }

    private static func extractInt64(_ value: Any) -> Int64? {
        if value is Bool { return nil }
        if let int64Value = value as? Int64 { return int64Value }
        if let intValue = value as? Int { return Int64(intValue) }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            if CFNumberIsFloatType(number) { return nil }
            return number.int64Value
        }
        return nil
    }
}
