import Foundation

protocol KeyValueCloudStore: AnyObject {
    func object(forKey aKey: String) -> Any?
    func set(_ anObject: Any?, forKey aKey: String)
    func removeObject(forKey aKey: String)
    var dictionaryRepresentation: [String: Any] { get }
    @discardableResult func synchronize() -> Bool
}

extension NSUbiquitousKeyValueStore: KeyValueCloudStore {}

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
        }
        pendingCloudRemovals.removeAll()

        for bookID in pendingCloudWrites {
            if let entry = entries[bookID] {
                cloud.set(Self.encodeCloudValue(entry), forKey: Self.cloudKey(for: bookID))
            }
        }
        pendingCloudWrites.removeAll()

        _ = pruneCloud(limit: maxEntries, target: pruneTarget)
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

        for (key, rawValue) in dict where key.hasPrefix(Self.cloudKeyPrefix) {
            let bookID = String(key.dropFirst(Self.cloudKeyPrefix.count))
            guard !bookID.isEmpty else { continue }
            seenBookIDs.insert(bookID)
            mergeSingle(
                bookID: bookID,
                cloudRawValue: rawValue,
                localChanged: &localChanged,
                cloudNeedsPush: &cloudNeedsPush
            )
        }

        for bookID in entries.keys where !seenBookIDs.contains(bookID) {
            pendingCloudRemovals.remove(bookID)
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
    }

    func handleExternalChange(userInfo: [AnyHashable: Any]?) {
        guard let userInfo else { return }

        let reason = (userInfo[NSUbiquitousKeyValueStoreChangeReasonKey] as? NSNumber)?.intValue
            ?? (userInfo[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int)

        if reason == NSUbiquitousKeyValueStoreQuotaViolationChange {
            let pruned = prune(limit: pruneTarget, target: pruneTarget, pruneCloudNow: true)
            if pruned.localChanged {
                saveLocal()
            }
            if pruned.cloudChanged {
                _ = cloud.synchronize()
            }
            return
        }

        if reason == NSUbiquitousKeyValueStoreInitialSyncChange
            || reason == NSUbiquitousKeyValueStoreAccountChange {
            mergeAll()
            return
        }

        guard let changedKeys = userInfo[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] else {
            return
        }

        var localChanged = false
        var cloudNeedsPush = false

        for key in changedKeys where key.hasPrefix(Self.cloudKeyPrefix) {
            let bookID = String(key.dropFirst(Self.cloudKeyPrefix.count))
            guard !bookID.isEmpty, let rawValue = cloud.object(forKey: key) else {
                continue
            }
            mergeSingle(
                bookID: bookID,
                cloudRawValue: rawValue,
                localChanged: &localChanged,
                cloudNeedsPush: &cloudNeedsPush
            )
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
    }

    // MARK: - Merge & prune helpers

    private func mergeSingle(
        bookID: String,
        cloudRawValue: Any,
        localChanged: inout Bool,
        cloudNeedsPush: inout Bool
    ) {
        guard let cloudEntry = Self.decodeCloudValue(cloudRawValue) else {
            return
        }

        if let localEntry = entries[bookID] {
            let cloudMillis = Self.toMillis(cloudEntry.updatedAt)
            let localMillis = Self.toMillis(localEntry.updatedAt)

            if cloudMillis > localMillis {
                entries[bookID] = cloudEntry
                pendingCloudWrites.remove(bookID)
                pendingCloudRemovals.remove(bookID)
                localChanged = true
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
        }
    }

    private func prune(limit: Int, target: Int, pruneCloudNow: Bool) -> (localChanged: Bool, cloudChanged: Bool) {
        let localChanged = pruneLocal(limit: limit, target: target, pruneCloudNow: pruneCloudNow)
        let cloudChanged = pruneCloudNow ? pruneCloud(limit: limit, target: target) : false
        return (localChanged, cloudChanged)
    }

    private func pruneLocal(limit: Int, target: Int, pruneCloudNow: Bool) -> Bool {
        guard entries.count > limit else { return false }

        let removeCount = entries.count - target
        guard removeCount > 0 else { return false }

        let sorted = entries.sorted { lhs, rhs in
            if lhs.value.updatedAt != rhs.value.updatedAt {
                return lhs.value.updatedAt < rhs.value.updatedAt
            }
            return lhs.key < rhs.key
        }

        for (bookID, _) in sorted.prefix(removeCount) {
            entries.removeValue(forKey: bookID)
            pendingCloudWrites.remove(bookID)
            if pruneCloudNow {
                cloud.removeObject(forKey: Self.cloudKey(for: bookID))
                pendingCloudRemovals.remove(bookID)
            } else {
                pendingCloudRemovals.insert(bookID)
            }
        }

        return true
    }

    private func pruneCloud(limit: Int, target: Int) -> Bool {
        let cloudKeys = cloud.dictionaryRepresentation.compactMap { key, value -> (key: String, updatedAt: Double)? in
            guard key.hasPrefix(Self.cloudKeyPrefix) else { return nil }
            let decoded = Self.decodeCloudValue(value)
            return (key, decoded?.updatedAt ?? -Double.infinity)
        }

        guard cloudKeys.count > limit else { return false }

        let removeCount = cloudKeys.count - target
        guard removeCount > 0 else { return false }

        let sorted = cloudKeys.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt < rhs.updatedAt
            }
            return lhs.key < rhs.key
        }

        var changed = false
        for item in sorted.prefix(removeCount) {
            cloud.removeObject(forKey: item.key)
            let bookID = String(item.key.dropFirst(Self.cloudKeyPrefix.count))
            pendingCloudWrites.remove(bookID)
            pendingCloudRemovals.remove(bookID)
            changed = true
        }
        return changed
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
