import Foundation
import Testing
@testable import PDFViewer

private final class FakeKVS: KeyValueCloudStore {
    var storage: [String: Any] = [:]
    var setCalls: [(key: String, value: Any?)] = []
    var removedKeys: [String] = []
    var synchronizeCount = 0

    func object(forKey aKey: String) -> Any? {
        storage[aKey]
    }

    func set(_ anObject: Any?, forKey aKey: String) {
        setCalls.append((aKey, anObject))
        if let anObject {
            storage[aKey] = anObject
        } else {
            storage.removeValue(forKey: aKey)
        }
    }

    func removeObject(forKey aKey: String) {
        removedKeys.append(aKey)
        storage.removeValue(forKey: aKey)
    }

    var dictionaryRepresentation: [String: Any] {
        storage
    }

    @discardableResult
    func synchronize() -> Bool {
        synchronizeCount += 1
        return true
    }
}

private final class ExternalChangeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [Set<String>] = []

    func append(_ ids: Set<String>) {
        lock.lock()
        batches.append(ids)
        lock.unlock()
    }

    var snapshot: [Set<String>] {
        lock.lock()
        let copy = batches
        lock.unlock()
        return copy
    }
}

@MainActor
struct ReadingProgressStoreTests {
    private func makeDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "ReadingProgressStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    private func makeStore(
        cloud: FakeKVS,
        defaults: UserDefaults,
        currentTime: @escaping () -> Double,
        notificationCenter: NotificationCenter = NotificationCenter(),
        maxEntries: Int = 900,
        pruneTarget: Int = 800
    ) -> ReadingProgressStore {
        ReadingProgressStore(
            cloud: cloud,
            defaults: defaults,
            now: { Date(timeIntervalSince1970: currentTime()) },
            notificationCenter: notificationCenter,
            cloudWriteDelay: .seconds(60),
            maxEntries: maxEntries,
            pruneTarget: pruneTarget
        )
    }

    @Test func recordPersistsLocallyAndFlushWritesCloudFormat() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cloud = FakeKVS()
        var nowTime = 1_700_000_000.0
        let store = makeStore(cloud: cloud, defaults: defaults, currentTime: { nowTime })

        store.record(pageIndex: 4, for: "i0123456789abcdef0123456789abcdef")

        #expect(store.pageIndex(for: "i0123456789abcdef0123456789abcdef") == 4)
        #expect(cloud.setCalls.isEmpty)

        // Reload from UserDefaults to confirm offline local persistence.
        let reloaded = makeStore(cloud: FakeKVS(), defaults: defaults, currentTime: { nowTime })
        #expect(reloaded.pageIndex(for: "i0123456789abcdef0123456789abcdef") == 4)

        store.flush()

        #expect(cloud.synchronizeCount == 1)
        let key = "p.i0123456789abcdef0123456789abcdef"
        let written = try #require(cloud.storage[key] as? [NSNumber])
        #expect(written.count == 2)
        #expect(written[0].int64Value == 4)
        #expect(written[1].int64Value == 1_700_000_000_000)
    }

    @Test func negativePageIndexAndDuplicateSamePageAreIgnored() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cloud = FakeKVS()
        var nowTime = 1_000.0
        let store = makeStore(cloud: cloud, defaults: defaults, currentTime: { nowTime })
        let bookID = "book-dup"

        store.record(pageIndex: -1, for: bookID)
        #expect(store.pageIndex(for: bookID) == nil)

        store.record(pageIndex: 3, for: bookID)
        store.flush()
        let initialSetCount = cloud.setCalls.count
        let initialEntry = store.entry(for: bookID)

        nowTime = 2_000.0
        store.record(pageIndex: 3, for: bookID)
        store.flush()

        #expect(store.entry(for: bookID) == initialEntry)
        #expect(cloud.setCalls.count == initialSetCount)
    }

    @Test func multipleRecordsBeforeFlushOnlyWriteFinalPage() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cloud = FakeKVS()
        var nowTime = 1_000.0
        let store = makeStore(cloud: cloud, defaults: defaults, currentTime: { nowTime })
        let bookID = "book-debounce"

        store.record(pageIndex: 1, for: bookID)
        nowTime = 1_001.0
        store.record(pageIndex: 2, for: bookID)
        nowTime = 1_002.0
        store.record(pageIndex: 7, for: bookID)

        #expect(cloud.setCalls.isEmpty)

        store.flush()

        #expect(cloud.setCalls.count == 1)
        let written = try #require(cloud.storage["p.\(bookID)"] as? [NSNumber])
        #expect(written[0].int64Value == 7)
        #expect(written[1].int64Value == 1_002_000)
    }

    @Test func externalChangeResolvesConflictsByTimestampAndIgnoresOtherKeys() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cloud = FakeKVS()
        let center = NotificationCenter()
        let nowTime = 5_000.0
        let store = makeStore(
            cloud: cloud,
            defaults: defaults,
            currentTime: { nowTime },
            notificationCenter: center
        )
        store.start()

        store.record(pageIndex: 10, for: "newer-cloud")
        store.record(pageIndex: 20, for: "older-cloud")
        store.record(pageIndex: 30, for: "equal-cloud")
        store.flush()
        cloud.setCalls.removeAll()

        cloud.storage["p.newer-cloud"] = [NSNumber(value: Int64(15)), NSNumber(value: Int64(6_000_000))]
        cloud.storage["p.older-cloud"] = [NSNumber(value: Int64(2)), NSNumber(value: Int64(4_000_000))]
        cloud.storage["p.equal-cloud"] = [NSNumber(value: Int64(99)), NSNumber(value: Int64(5_000_000))]
        cloud.storage["other.key"] = [NSNumber(value: Int64(1)), NSNumber(value: Int64(9_999_000))]

        center.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud,
            userInfo: [
                NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreServerChange,
                NSUbiquitousKeyValueStoreChangedKeysKey: [
                    "p.newer-cloud",
                    "p.older-cloud",
                    "p.equal-cloud",
                    "other.key"
                ]
            ]
        )

        #expect(store.pageIndex(for: "newer-cloud") == 15)
        #expect(store.pageIndex(for: "older-cloud") == 20)
        #expect(store.pageIndex(for: "equal-cloud") == 30)
        #expect(store.pageIndex(for: "other.key") == nil)

        store.flush()
        let pushedOlder = try #require(cloud.storage["p.older-cloud"] as? [NSNumber])
        #expect(pushedOlder[0].int64Value == 20)
        #expect(pushedOlder[1].int64Value == 5_000_000)
        #expect(cloud.setCalls.contains { $0.key == "p.older-cloud" })
        #expect(!cloud.setCalls.contains { $0.key == "p.equal-cloud" })
    }

    @Test func tolerantDecodingSupportsSingleIntAndIgnoresMalformedValues() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cloud = FakeKVS()
        cloud.storage["p.single-int"] = 12
        cloud.storage["p.bad-string"] = "12"
        cloud.storage["p.bad-bool"] = true
        cloud.storage["p.bad-empty-array"] = [Any]()
        cloud.storage["p.bad-negative"] = [NSNumber(value: Int64(-1)), NSNumber(value: Int64(1000))]
        cloud.storage["p.bad-float"] = [NSNumber(value: 1.5), NSNumber(value: Int64(1000))]
        cloud.storage["p.bad-dict"] = ["page": 1]

        let store = makeStore(cloud: cloud, defaults: defaults, currentTime: { 100.0 })
        store.mergeAll()

        #expect(store.pageIndex(for: "single-int") == 12)
        #expect(store.entry(for: "single-int")?.updatedAt == 0)
        #expect(store.pageIndex(for: "bad-string") == nil)
        #expect(store.pageIndex(for: "bad-bool") == nil)
        #expect(store.pageIndex(for: "bad-empty-array") == nil)
        #expect(store.pageIndex(for: "bad-negative") == nil)
        #expect(store.pageIndex(for: "bad-float") == nil)
        #expect(store.pageIndex(for: "bad-dict") == nil)
    }

    @Test func mergeAllAndInitialSyncPushLocalOnlyAndPullCloudOnly() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cloud = FakeKVS()
        let center = NotificationCenter()
        let store = makeStore(
            cloud: cloud,
            defaults: defaults,
            currentTime: { 2_000.0 },
            notificationCenter: center
        )

        store.record(pageIndex: 6, for: "local-only")
        cloud.storage.removeAll()
        cloud.setCalls.removeAll()
        cloud.storage["p.cloud-only"] = [NSNumber(value: Int64(8)), NSNumber(value: Int64(3_000_000))]

        store.start()
        store.flush()

        #expect(store.pageIndex(for: "cloud-only") == 8)
        let pushedLocal = try #require(cloud.storage["p.local-only"] as? [NSNumber])
        #expect(pushedLocal[0].int64Value == 6)

        // AccountChange should also trigger mergeAll.
        cloud.storage["p.account-book"] = [NSNumber(value: Int64(11)), NSNumber(value: Int64(4_000_000))]
        center.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud,
            userInfo: [
                NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreAccountChange
            ]
        )
        #expect(store.pageIndex(for: "account-book") == 11)
    }

    @Test func pruningEvictsOldestFromLocalAndCloudAndHandlesQuotaViolation() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cloud = FakeKVS()
        let center = NotificationCenter()
        var nowTime = 100.0
        let store = makeStore(
            cloud: cloud,
            defaults: defaults,
            currentTime: { nowTime },
            notificationCenter: center,
            maxEntries: 5,
            pruneTarget: 3
        )
        store.start()

        for i in 1...5 {
            nowTime = Double(i * 10)
            store.record(pageIndex: i, for: "book-\(i)")
        }
        store.flush()
        #expect(cloud.storage.keys.filter { $0.hasPrefix("p.") }.count == 5)

        // Adding a 6th book exceeds maxEntries (5), pruning down to pruneTarget (3).
        nowTime = 60.0
        store.record(pageIndex: 6, for: "book-6")
        store.flush()

        #expect(store.pageIndex(for: "book-1") == nil)
        #expect(store.pageIndex(for: "book-2") == nil)
        #expect(store.pageIndex(for: "book-3") == nil)
        #expect(store.pageIndex(for: "book-4") == 4)
        #expect(store.pageIndex(for: "book-5") == 5)
        #expect(store.pageIndex(for: "book-6") == 6)

        let cloudKeys = cloud.storage.keys.filter { $0.hasPrefix("p.") }
        #expect(cloudKeys.count == 3)
        #expect(cloud.storage["p.book-1"] == nil)
        #expect(cloud.storage["p.book-2"] == nil)
        #expect(cloud.storage["p.book-3"] == nil)
        #expect(cloud.storage["p.book-6"] != nil)

        // QuotaViolation forces prune down to pruneTarget even if count <= maxEntries.
        nowTime = 70.0
        store.record(pageIndex: 7, for: "book-7")
        store.flush()
        #expect(cloud.storage.keys.filter { $0.hasPrefix("p.") }.count == 4)

        center.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud,
            userInfo: [
                NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreQuotaViolationChange
            ]
        )

        #expect(store.pageIndex(for: "book-4") == nil)
        #expect(store.pageIndex(for: "book-5") == 5)
        #expect(store.pageIndex(for: "book-6") == 6)
        #expect(store.pageIndex(for: "book-7") == 7)
        #expect(cloud.storage.keys.filter { $0.hasPrefix("p.") }.count == 3)
    }

    @Test func offlineModeWorksWithEmptyCloud() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let emptyCloud = FakeKVS()
        let firstLaunch = makeStore(cloud: emptyCloud, defaults: defaults, currentTime: { 10.0 })
        firstLaunch.start()
        firstLaunch.record(pageIndex: 9, for: "offline-book")

        let secondLaunch = makeStore(cloud: FakeKVS(), defaults: defaults, currentTime: { 20.0 })
        secondLaunch.start()

        #expect(secondLaunch.pageIndex(for: "offline-book") == 9)
    }

    @Test func externalChangeNotifiesAffectedBookIDsOnlyWhenRemoteIsNewer() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cloud = FakeKVS()
        let center = NotificationCenter()
        let nowTime = 5_000.0
        let store = makeStore(
            cloud: cloud,
            defaults: defaults,
            currentTime: { nowTime },
            notificationCenter: center
        )
        store.start()

        store.record(pageIndex: 10, for: "book-newer")
        store.record(pageIndex: 20, for: "book-older")
        store.record(pageIndex: 30, for: "book-equal")
        store.flush()

        let collector = ExternalChangeCollector()
        let observer = center.addObserver(
            forName: ReadingProgressStore.progressDidChangeExternallyNotification,
            object: store,
            queue: nil
        ) { notification in
            if let ids = notification.userInfo?[ReadingProgressStore.changedBookIDsUserInfoKey] as? Set<String> {
                collector.append(ids)
            }
        }
        defer { center.removeObserver(observer) }

        cloud.storage["p.book-newer"] = [NSNumber(value: Int64(15)), NSNumber(value: Int64(6_000_000))]
        cloud.storage["p.book-older"] = [NSNumber(value: Int64(2)), NSNumber(value: Int64(4_000_000))]
        cloud.storage["p.book-equal"] = [NSNumber(value: Int64(99)), NSNumber(value: Int64(5_000_000))]

        center.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud,
            userInfo: [
                NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreServerChange,
                NSUbiquitousKeyValueStoreChangedKeysKey: [
                    "p.book-newer",
                    "p.book-older",
                    "p.book-equal"
                ]
            ]
        )

        #expect(collector.snapshot.count == 1)
        #expect(collector.snapshot.first == Set(["book-newer"]))
        #expect(store.pageIndex(for: "book-newer") == 15)
        #expect(store.pageIndex(for: "book-older") == 20)
        #expect(store.pageIndex(for: "book-equal") == 30)

        // Older/equal-only external change must not emit notification or regress state.
        cloud.storage["p.book-newer"] = [NSNumber(value: Int64(1)), NSNumber(value: Int64(5_500_000))]
        center.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud,
            userInfo: [
                NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreServerChange,
                NSUbiquitousKeyValueStoreChangedKeysKey: ["p.book-newer"]
            ]
        )

        #expect(collector.snapshot.count == 1)
        #expect(store.pageIndex(for: "book-newer") == 15)
    }

    @Test func externalDeletionRemovesLocalEntryAndPreventsResurrectionOnMerge() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cloud = FakeKVS()
        let center = NotificationCenter()
        let store = makeStore(
            cloud: cloud,
            defaults: defaults,
            currentTime: { 1_000.0 },
            notificationCenter: center
        )
        store.start()

        store.record(pageIndex: 4, for: "book-deleted-event")
        store.record(pageIndex: 7, for: "book-deleted-quietly")
        store.record(pageIndex: 9, for: "book-kept")
        store.flush()
        cloud.setCalls.removeAll()

        // Simulate remote deletion notified via ServerChange changedKeys.
        cloud.storage.removeValue(forKey: "p.book-deleted-event")
        center.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud,
            userInfo: [
                NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreServerChange,
                NSUbiquitousKeyValueStoreChangedKeysKey: ["p.book-deleted-event"]
            ]
        )

        #expect(store.pageIndex(for: "book-deleted-event") == nil)

        // Simulate previously synced key missing from cloud on subsequent mergeAll.
        cloud.storage.removeValue(forKey: "p.book-deleted-quietly")
        store.mergeAll()
        store.flush()

        #expect(store.pageIndex(for: "book-deleted-quietly") == nil)
        #expect(cloud.storage["p.book-deleted-event"] == nil)
        #expect(cloud.storage["p.book-deleted-quietly"] == nil)
        #expect(!cloud.setCalls.contains { $0.key == "p.book-deleted-event" || $0.key == "p.book-deleted-quietly" })
        #expect(store.pageIndex(for: "book-kept") == 9)

        // Persisted local store also reflects the deletions.
        let reloaded = makeStore(cloud: FakeKVS(), defaults: defaults, currentTime: { 1_000.0 })
        #expect(reloaded.pageIndex(for: "book-deleted-event") == nil)
        #expect(reloaded.pageIndex(for: "book-deleted-quietly") == nil)
        #expect(reloaded.pageIndex(for: "book-kept") == 9)
    }

    @Test func quotaViolationEvictsOldestEntriesEvenBelowPruneTargetAndSparesActiveBook() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cloud = FakeKVS()
        let center = NotificationCenter()
        var nowTime = 100.0
        let store = makeStore(
            cloud: cloud,
            defaults: defaults,
            currentTime: { nowTime },
            notificationCenter: center,
            maxEntries: 900,
            pruneTarget: 800
        )
        store.start()

        for i in 1...5 {
            nowTime = Double(i * 10)
            store.record(pageIndex: i, for: "book-\(i)")
        }
        store.flush()
        #expect(cloud.storage.keys.filter { $0.hasPrefix("p.") }.count == 5)

        // 5 entries <= 800 pruneTarget: quota violation must still evict oldest 20% (1 entry).
        center.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud,
            userInfo: [
                NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreQuotaViolationChange
            ]
        )

        #expect(store.pageIndex(for: "book-1") == nil)
        #expect(cloud.storage["p.book-1"] == nil)
        #expect(store.pageIndex(for: "book-2") == 2)
        #expect(cloud.storage.keys.filter { $0.hasPrefix("p.") }.count == 4)

        // Active book should be spared even if it is the oldest remaining entry.
        store.activeBookID = "book-2"
        center.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud,
            userInfo: [
                NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreQuotaViolationChange
            ]
        )

        #expect(store.pageIndex(for: "book-2") == 2)
        #expect(cloud.storage["p.book-2"] != nil)
        #expect(store.pageIndex(for: "book-3") == nil)
        #expect(cloud.storage["p.book-3"] == nil)
        #expect(cloud.storage.keys.filter { $0.hasPrefix("p.") }.count == 3)

        let reloaded = makeStore(cloud: FakeKVS(), defaults: defaults, currentTime: { nowTime })
        #expect(reloaded.pageIndex(for: "book-1") == nil)
        #expect(reloaded.pageIndex(for: "book-3") == nil)
        #expect(reloaded.pageIndex(for: "book-2") == 2)
    }

    @Test func progressSaveGuardSuppressesProgrammaticChangesOnly() {
        var guardState = ReadingProgressSaveGuard()

        // Initial restore changing page (1 -> 42): suppressed once, then user turns record.
        guardState.suppress(targetPage: 42, currentPage: 1)
        let r1 = guardState.shouldRecord(newPage: 42)
        #expect(!r1)
        let r2 = guardState.shouldRecord(newPage: 43)
        #expect(r2)
        let r3 = guardState.shouldRecord(newPage: 42)
        #expect(r3)

        // Initial restore to same page (1 -> 1): onChange won't fire, so first user turn must record.
        guardState.suppress(targetPage: 1, currentPage: 1)
        #expect(guardState.suppressedPage == nil)
        let r4 = guardState.shouldRecord(newPage: 2)
        #expect(r4)

        // External KVS update (10 -> 25): suppressed once, subsequent user turn records.
        guardState.suppress(targetPage: 25, currentPage: 10)
        let r5 = guardState.shouldRecord(newPage: 25)
        #expect(!r5)
        let r6 = guardState.shouldRecord(newPage: 26)
        #expect(r6)

        // User changes to another page before suppressed page arrives: clears suppression cleanly.
        guardState.suppress(targetPage: 42, currentPage: 1)
        let r7 = guardState.shouldRecord(newPage: 50)
        #expect(r7)
        #expect(guardState.suppressedPage == nil)
    }
}
