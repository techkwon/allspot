import CoreServices
import Foundation

public struct IndexConfiguration: Sendable, Equatable {
    public var roots: [String]
    public var excludedPaths: [String]
    /// 사정이 있어 이번에만 건너뛰는 폴더(예: 전체 디스크 접근 권한이 없어 열면 허용 창이 뜨는 폴더).
    /// 해시에 넣지 않으므로 이 목록이 바뀌어도 저장본을 버리지 않고, 새로 열린 폴더만 더 훑는다.
    public var skippedPaths: [String]

    public init(roots: [String] = ["/"], excludedPaths: [String] = IndexConfiguration.defaultExcludedPaths, skippedPaths: [String] = []) {
        // FSEvents는 심볼릭 링크를 푼 실제 경로(/tmp → /private/tmp)로 알려 주므로 뿌리도 실제 경로로 맞춘다.
        self.roots = roots.map { root in
            guard let resolved = realpath(root, nil) else { return root }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        self.excludedPaths = excludedPaths
        self.skippedPaths = skippedPaths
    }

    var allExcludedPaths: [String] { excludedPaths + skippedPaths }

    /// /System/Volumes는 /Users 등과 내용이 겹치고(firmlink), /Volumes는 외장·네트워크 디스크라 기본으로 뺀다.
    public static let defaultExcludedPaths = [
        "/System/Volumes", "/Volumes", "/dev", "/net", "/home", "/cores",
        "/private/var/vm", "/private/var/folders", "/.Spotlight-V100", "/.fseventsd", "/.DocumentRevisions-V100",
    ]

    /// 설정이 바뀌었는지 알아보는 고정 해시(FNV-1a). Swift의 Hasher는 실행마다 값이 달라 못 쓴다.
    public var stableHash: UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in (roots.joined(separator: "\n") + "\u{0}" + excludedPaths.joined(separator: "\n")).utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return hash
    }
}

public enum IndexStatus: Equatable, Sendable {
    case starting
    case loadingCache
    case scanning(Int)
    case ready(Int)
}

/// 색인의 생애를 맡는다: 저장본 읽기 → (없으면) 전체 훑기 → FSEvents로 실시간 반영 → 주기적으로 저장.
public final class IndexController: @unchecked Sendable {
    public let index = FileIndex()
    public private(set) var configuration: IndexConfiguration
    public let cacheURL: URL?
    /// 읽기 전용: 저장본을 읽고 FSEvents로 따라잡기만 한다(저장·전체 훑기를 하지 않음). 앱 밖의 도구(CLI·MCP)가 쓴다.
    public let readOnly: Bool
    /// 읽기 전용인데 저장본이 없거나 맞지 않아 색인이 비었을 때 참
    public private(set) var cacheMissing = false

    /// 색인 내용이 바뀌었을 때(여러 번 불릴 수 있다).
    public var onChange: (@Sendable () -> Void)?
    public var onStatus: (@Sendable (IndexStatus) -> Void)?

    private let queue = DispatchQueue(label: "allspot.index", qos: .utility)
    private var stream: FSEventStreamRef?
    private var lastEventId: UInt64 = 0
    private var dirty = false
    private var saveTimer: DispatchSourceTimer?
    private var orderTimer: DispatchSourceTimer?
    private var scanCancelled = false
    private let caughtUpCondition = NSCondition()
    private var isCaughtUp = false
    private let loadedCondition = NSCondition()
    private var isLoaded = false

    /// FSEvents 알림은 이 큐에서 받아 적어만 두고, 색인 고치기는 색인 큐에서 따로 한다.
    /// 받는 쪽이 오래 붙잡혀 있으면 macOS가 알림을 버리고 "전부 다시 읽어라"를 보내기 때문이다.
    private let eventQueue = DispatchQueue(label: "allspot.events", qos: .utility)
    private let eventLock = NSLock()
    private var pendingShallow = Set<String>()
    private var pendingDeep = Set<String>()
    private var pendingHistoryDone = false
    private var pendingEventId: UInt64 = 0
    private var drainScheduled = false
    private var nextDrain = Date.distantPast
    /// 전체 다시 맞추기를 미뤄 둔 상태인지, 그리고 언제부터 다시 해도 되는지
    private var fullReconcileDeferred = false
    private var nextFullReconcile = Date.distantPast
    /// 쌓아 둔 폴더가 이보다 많아지면 하나씩 읽는 대신 전체를 한 번 맞춘다.
    static let maxPendingPaths = 200_000

    public init(configuration: IndexConfiguration = IndexConfiguration(), cacheURL: URL? = IndexController.defaultCacheURL,
                readOnly: Bool = false) {
        self.configuration = configuration
        self.cacheURL = cacheURL
        self.readOnly = readOnly
    }

    /// 앱 설정(UserDefaults)에 맞춘 구성. 앱 밖의 도구가 앱이 저장한 색인을 그대로 읽을 때 쓴다.
    public static func appConfiguration() -> IndexConfiguration {
        let defaults = UserDefaults(suiteName: "com.techkwon.allspot")
        let excluded = defaults?.stringArray(forKey: "excludedPaths") ?? IndexConfiguration.defaultExcludedPaths
        return IndexConfiguration(roots: ["/"], excludedPaths: excluded)
    }

    /// 저장본을 읽은 뒤 저장 시점 이후의 변경(FSEvents 기록)을 다 받을 때까지 기다린다. 한 번 따라잡은 뒤에는 바로 돌아온다.
    @discardableResult
    public func waitUntilCaughtUp(timeout: TimeInterval) -> Bool {
        caughtUpCondition.lock()
        defer { caughtUpCondition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while !isCaughtUp {
            if !caughtUpCondition.wait(until: deadline) { return isCaughtUp }
        }
        return true
    }

    /// 저장본 불러오기(성공이든 없음이든)가 끝날 때까지 기다린다. 따라잡기를 건너뛰는 빠른 검색도 이것은 기다려야 한다.
    @discardableResult
    public func waitUntilLoaded(timeout: TimeInterval) -> Bool {
        loadedCondition.lock()
        defer { loadedCondition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while !isLoaded {
            if !loadedCondition.wait(until: deadline) { return isLoaded }
        }
        return true
    }

    private func signalLoaded() {
        loadedCondition.lock()
        isLoaded = true
        loadedCondition.broadcast()
        loadedCondition.unlock()
    }

    private func signalCaughtUp() {
        caughtUpCondition.lock()
        isCaughtUp = true
        caughtUpCondition.broadcast()
        caughtUpCondition.unlock()
    }

    public static var defaultCacheURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Allspot", isDirectory: true)
            .appendingPathComponent("index.v2.bin")
    }

    public func start() {
        queue.async { [self] in
            status(.loadingCache)
            let started = Date()
            if let cacheURL, let eventId = index.load(from: cacheURL, expectedConfigHash: configuration.stableHash) {
                if !readOnly { NSLog("Allspot: 저장본에서 \(index.liveCount)개 항목을 \(Int(Date().timeIntervalSince(started) * 1000))ms에 불러옴") }
                // 저장한 번호가 지금 번호보다 크면 FSEvents 기록이 새로 시작된 것이라(macOS 업데이트 등) 그 사이 변경을 받을 수 없다.
                // 지금부터 받기 시작하고, 앱이면 디스크와 색인을 한 번 맞춰 놓친 변경을 메운다.
                let historyLost = eventId > FSEventsGetCurrentEventId()
                let since = historyLost ? 0 : eventId
                lastEventId = historyLost ? FSEventsGetCurrentEventId() : eventId
                status(.ready(index.liveCount))
                signalLoaded()
                onChange?()
                startWatching(since: since)
                if readOnly {
                    if since == 0 { signalCaughtUp() }
                    return
                }
                if historyLost {
                    NSLog("Allspot: 변경 기록이 새로 시작되어 디스크와 색인을 한 번 맞춤")
                    dirty = true
                    reconcile(deep: ["/"], shallow: [])
                }
                scanNewlyAllowedPaths()
                if index.loadedLegacyFormat {
                    // 예전 형식은 메모리로 다 읽어 들였으므로, 새 형식으로 바로 저장해 파일을 비춰 쓰게 한다.
                    dirty = true
                    save()
                }
            } else if readOnly {
                cacheMissing = true
                status(.ready(0))
                signalLoaded()
                signalCaughtUp()
                return
            } else {
                fullScanLocked()
            }
            startTimers()
        }
    }

    /// 설정을 바꾸고(또는 그대로) 처음부터 다시 훑는다.
    public func rebuild(configuration newConfiguration: IndexConfiguration? = nil) {
        scanCancelled = true
        queue.async { [self] in
            scanCancelled = false
            if let newConfiguration { configuration = newConfiguration }
            stopWatching()
            fullScanLocked()
        }
    }

    /// 색인 큐에 밀린 일(불러오기·따라잡기·맞추기)이 끝날 때까지 기다린다.
    public func waitUntilIdle() {
        queue.sync {}
    }

    /// path 아래를 디스크와 지금 맞춘다(끝날 때까지 기다린다). 달라진 것만 고친다.
    public func resync(_ path: String) {
        // 색인은 심볼릭 링크를 푼 실제 경로(/tmp → /private/tmp)로 되어 있다.
        var path = path
        if let resolved = realpath(path, nil) {
            path = String(cString: resolved)
            free(resolved)
        }
        queue.sync {
            let before = index.lock.read { index.generation }
            rescanSubtree(path)
            if index.lock.read({ index.generation }) != before {
                dirty = true
                status(.ready(index.liveCount))
                onChange?()
            }
        }
    }

    /// 지금까지의 색인을 저장한다. wait가 참이면 끝날 때까지 기다린다(앱 종료 때).
    public func save(wait: Bool = false) {
        let work = { [self] in
            guard dirty, !readOnly, let cacheURL else { return }
            do {
                try index.save(to: cacheURL, eventId: lastEventId, configHash: configuration.stableHash)
                try? configuration.skippedPaths.joined(separator: "\n").write(to: skippedListURL(cacheURL), atomically: true, encoding: .utf8)
                dirty = false
                // 압축하며 잠깐 두 배로 늘었던 메모리를 시스템에 돌려준다.
                malloc_zone_pressure_relief(nil, 0)
            } catch {
                NSLog("Allspot: 색인 저장 실패 \(error)")
            }
        }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }

    // MARK: - 전체 훑기

    private func fullScanLocked() {
        let eventId = FSEventsGetCurrentEventId()
        index.reset()
        status(.scanning(0))
        let starts: [(Int32, String)] = index.lock.write {
            configuration.roots.map { root in (index.ensureDirectoryLocked(root), root) }
        }
        let scanner = makeScanner()
        scanner.onProgress = { [weak self] in
            guard let self else { return }
            self.status(.scanning(self.index.liveCount))
            self.onChange?()
        }
        let started = Date()
        scanner.scan(starts)
        guard !scanCancelled else { return }
        NSLog("Allspot: \(index.liveCount)개 항목을 \(String(format: "%.1f", Date().timeIntervalSince(started)))초에 읽음")
        index.rebuildNameOrder()
        lastEventId = eventId
        dirty = true
        status(.ready(index.liveCount))
        onChange?()
        // 훑는 동안 생긴 변경은 훑기 시작 시점의 번호부터 다시 받아 반영한다.
        startWatching(since: eventId)
        save()
    }

    private func makeScanner(threadCount: Int? = nil) -> Scanner {
        let scanner = threadCount.map { Scanner(index: index, excluded: configuration.allExcludedPaths, threadCount: $0) }
            ?? Scanner(index: index, excluded: configuration.allExcludedPaths)
        scanner.isCancelled = { [weak self] in self?.scanCancelled ?? true }
        return scanner
    }

    private func skippedListURL(_ cacheURL: URL) -> URL {
        cacheURL.deletingPathExtension().appendingPathExtension("skipped.txt")
    }

    /// 저장할 때는 건너뛰었지만 지금은 열 수 있는 폴더(권한을 새로 받은 경우)만 더 훑는다.
    private func scanNewlyAllowedPaths() {
        guard let cacheURL, let saved = try? String(contentsOf: skippedListURL(cacheURL), encoding: .utf8) else { return }
        let previouslySkipped = saved.split(separator: "\n").map(String.init)
        let newlyAllowed = previouslySkipped.filter {
            !configuration.skippedPaths.contains($0) && !Scanner.isExcluded($0, configuration.excludedPaths)
        }
        guard !newlyAllowed.isEmpty else { return }
        let started = Date()
        for path in newlyAllowed { rescanSubtree(path) }
        NSLog("Allspot: 새로 열린 폴더 \(newlyAllowed.count)곳을 \(String(format: "%.1f", Date().timeIntervalSince(started)))초에 더 읽음")
        dirty = true
        status(.ready(index.liveCount))
        onChange?()
        save()
    }

    private func status(_ s: IndexStatus) {
        onStatus?(s)
    }

    static let saveInterval: TimeInterval = 1800

    private func startTimers() {
        let save = DispatchSource.makeTimerSource(queue: queue)
        // 색인 파일은 500MB쯤이라 자주 쓰면 디스크 기록이 하루 100GB를 넘는다(5분마다일 때 실제로 11분에 2.1GB).
        // 끝낼 때 저장하고, 못 저장한 변경은 다음 시작 때 FSEvents 기록으로 따라잡으므로 30분에 한 번이면 충분하다.
        save.schedule(deadline: .now() + Self.saveInterval, repeating: Self.saveInterval)
        save.setEventHandler { [weak self] in self?.save() }
        save.resume()
        saveTimer = save

        // 변경으로 늘어난 "정렬 안 된 꼬리"가 커지면 이름 순서를 다시 만든다.
        let order = DispatchSource.makeTimerSource(queue: queue)
        order.schedule(deadline: .now() + 30, repeating: 30)
        order.setEventHandler { [weak self] in
            guard let self else { return }
            if self.fullReconcileDeferred && Date() >= self.nextFullReconcile {
                self.reconcile(deep: ["/"], shallow: [])
            }
            self.rescanDeferredLarge()
            if self.index.tombstoneRatio > 0.2 {
                self.index.compact()
                self.onChange?()
            } else if self.index.nameOrderLag > 20_000 {
                self.index.rebuildNameOrder()
            }
        }
        order.resume()
        orderTimer = order
    }

    // MARK: - FSEvents

    private func startWatching(since eventId: UInt64) {
        stopWatching()
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let info else { return }
            let controller = Unmanaged<IndexController>.fromOpaque(info).takeUnretainedValue()
            let array = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as! [String]
            var events: [(String, UInt32, UInt64)] = []
            events.reserveCapacity(count)
            for i in 0..<count { events.append((array[i], flags[i], ids[i])) }
            controller.receive(events)
        }
        let createFlags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(nil, callback, &context, configuration.roots as CFArray,
                                               eventId == 0 ? FSEventStreamEventId(kFSEventStreamEventIdSinceNow) : eventId,
                                               readOnly ? 0.05 : 1.0, createFlags) else {
            NSLog("Allspot: FSEvents 감시를 시작하지 못함")
            return
        }
        FSEventStreamSetDispatchQueue(stream, eventQueue)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    private func stopWatching() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    /// FSEvents 묶음을 받아 적어 둔다(알림 큐에서 불린다). 같은 폴더의 알림은 하나로 합쳐진다.
    func receive(_ events: [(String, UInt32, UInt64)]) {
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
        eventLock.lock()
        for (rawPath, flags, id) in events {
            if Self.debug { NSLog("Allspot 이벤트: \(rawPath) flags=\(String(flags, radix: 16)) id=\(id)") }
            if id > pendingEventId { pendingEventId = id }
            if flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { pendingHistoryDone = true; continue }
            if flags & UInt32(kFSEventStreamEventFlagEventIdsWrapped) != 0 { continue }
            let path = Self.normalize(rawPath)
            if flags & mustScan != 0 || flags & UInt32(kFSEventStreamEventFlagRootChanged) != 0 {
                pendingDeep.insert(path)
            } else {
                pendingShallow.insert(path)
            }
        }
        if pendingShallow.count > Self.maxPendingPaths {
            pendingShallow.removeAll()
            pendingDeep.insert("/")
        }
        let schedule = !drainScheduled
        drainScheduled = true
        let notBefore = nextDrain
        eventLock.unlock()
        if schedule {
            let wait = notBefore.timeIntervalSinceNow
            if wait > 0 {
                queue.asyncAfter(deadline: .now() + wait) { [self] in drainEvents() }
            } else {
                queue.async { [self] in drainEvents() }
            }
        }
    }

    /// 적어 둔 알림을 꺼내 색인에 반영한다(색인 큐에서 불린다).
    private func drainEvents() {
        eventLock.lock()
        let shallow = pendingShallow, deep = pendingDeep
        let historyDone = pendingHistoryDone, eventId = pendingEventId
        pendingShallow = []
        pendingDeep = []
        pendingHistoryDone = false
        drainScheduled = false
        eventLock.unlock()
        // 기록을 다 받았으면 이 묶음까지 반영한 뒤 기다리는 쪽(waitUntilCaughtUp)을 깨운다.
        defer { if historyDone { signalCaughtUp() } }
        if eventId > lastEventId { lastEventId = eventId }
        let started = Date()
        reconcile(deep: deep, shallow: shallow)
        // 반영이 무거웠으면(항목이 수천 개인 폴더가 쉬지 않고 바뀔 때) 그 네 배만큼 쉬었다가 다음 묶음을 반영한다.
        // 쉬는 동안의 알림은 폴더별로 하나로 합쳐지므로 같은 폴더를 거듭 읽지 않는다. 가벼운 반영은 바로 이어진다.
        let took = Date().timeIntervalSince(started)
        // 읽기 전용 도구는 한 번 따라잡고 끝나므로 쉬지 않는다.
        if took > 0.05 && !readOnly {
            eventLock.lock()
            nextDrain = Date().addingTimeInterval(min(10, took * 4))
            eventLock.unlock()
        }
    }

    private static func isInside(_ path: String, _ ancestor: String) -> Bool {
        path == ancestor || path.hasPrefix(ancestor == "/" ? "/" : ancestor + "/")
    }

    /// deep은 그 아래 전부를, shallow는 그 폴더 한 층만 디스크와 맞춘다.
    private func reconcile(deep rawDeep: Set<String>, shallow rawShallow: Set<String>) {
        let excluded = configuration.allExcludedPaths
        var deep: [String] = []
        // 겹치는 것은 가장 위 폴더 하나만 남긴다.
        for path in rawDeep.sorted(by: { $0.utf8.count < $1.utf8.count })
        where !Scanner.isExcluded(path, excluded) && !deep.contains(where: { Self.isInside(path, $0) }) {
            deep.append(path)
        }
        if deep.contains("/") {
            // 디스크 전체를 맞추는 일은 무겁다. 읽기 전용 도구는 하지 않고(앱이 저장본을 고친다), 앱도 연달아 하지 않는다.
            if readOnly || Date() < nextFullReconcile {
                fullReconcileDeferred = !readOnly
                deep.removeAll { $0 == "/" }
            } else {
                fullReconcileDeferred = false
            }
        }
        let shallow = rawShallow.filter { path in
            !Scanner.isExcluded(path, excluded) && !deep.contains(where: { Self.isInside(path, $0) })
        }
        guard !shallow.isEmpty || !deep.isEmpty else { return }
        let before = index.lock.read { index.generation }
        for path in deep {
            let started = Date()
            rescanSubtree(path)
            if path == "/" {
                let took = Date().timeIntervalSince(started)
                nextFullReconcile = Date().addingTimeInterval(max(900, took * 20))
                NSLog("Allspot: 디스크 전체를 \(String(format: "%.1f", took))초에 색인과 맞춤 (\(index.liveCount)개)")
            }
        }
        rescannedInPass = []
        for path in shallow { rescanDirectory(path, depth: 0) }
        rescannedInPass = []
        if index.lock.read({ index.generation }) != before {
            dirty = true
            status(.ready(index.liveCount))
            onChange?()
        }
    }

    static let debug = ProcessInfo.processInfo.environment["ALLSPOT_DEBUG"] != nil

    /// FSEvents가 데이터 볼륨의 실제 경로(/System/Volumes/Data/...)로 알려 줄 때를 대비해 보통 경로로 바꾼다.
    static func normalize(_ path: String) -> String {
        var p = path
        if p.hasPrefix("/System/Volumes/Data/") { p = String(p.dropFirst("/System/Volumes/Data".count)) }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p.isEmpty ? "/" : p
    }

    private func isInsideRoots(_ path: String) -> Bool {
        configuration.roots.contains { $0 == "/" || path == $0 || path.hasPrefix($0 + "/") }
    }

    /// 이번 반영에서 이미 읽은 폴더(사라진 폴더 여럿이 같은 부모로 올라올 때 부모를 한 번만 읽는다)
    private var rescannedInPass = Set<String>()

    static let largeDirectoryThreshold = 5_000
    static let largeDirectoryInterval: TimeInterval = 300
    private var largeScanned: [String: Date] = [:]
    private var deferredLarge = Set<String>()
    /// 저장본이 저장 간격(30분)에 여유를 더한 시간 안에 쓰였으면 앱이 살아서 색인을 돌보고 있는 것이다.
    private lazy var savedIndexIsFresh: Bool = {
        guard let url = cacheURL,
              let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(modified) < Self.saveInterval + 600
    }()

    /// 미뤄 둔 큰 폴더 가운데 쉴 만큼 쉰 것을 다시 읽는다(색인 큐에서 불린다).
    private func rescanDeferredLarge() {
        let now = Date()
        let due = deferredLarge.filter { now.timeIntervalSince(largeScanned[$0] ?? .distantPast) >= Self.largeDirectoryInterval }
        guard !due.isEmpty else { return }
        reconcile(deep: [], shallow: due)
    }

    private func rescanDirectory(_ path: String, depth: Int) {
        guard depth < 64, isInsideRoots(path) else { return }
        if depth > 0 && !rescannedInPass.insert(path).inserted { return }
        let parentPath = (path as NSString).deletingLastPathComponent
        guard let id = index.lookup(path), index.lock.read({ index.flags[Int(id)] & EntryFlag.directory != 0 }) else {
            // 아직 색인에 없는 폴더면 부모를 다시 읽어 새 폴더를 들인다.
            if parentPath != path { rescanDirectory(parentPath, depth: depth + 1) }
            return
        }
        // 항목이 수천 개를 넘는 폴더(브라우저 캐시 등)는 한 번 읽는 데 1초 넘게 걸리고 쉬지 않고 바뀐다.
        // 알림마다 읽지 않고 5분에 한 번만 읽는다(미뤄 둔 폴더는 타이머가 다시 읽는다).
        if depth == 0, index.lock.read({ index.childCountLocked(id) }) >= Self.largeDirectoryThreshold {
            // 읽기 전용 도구는 앱이 방금 저장한 색인이면 그대로 믿는다.
            if readOnly && savedIndexIsFresh { return }
            if let last = largeScanned[path], Date().timeIntervalSince(last) < Self.largeDirectoryInterval {
                deferredLarge.insert(path)
                return
            }
            largeScanned[path] = Date()
            deferredLarge.remove(path)
        }
        var batch = EntryBatch()
        let bufferSize = 256 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        let error = Scanner.list(path, into: &batch, buffer: buffer, bufferSize: bufferSize)
        if Self.debug { NSLog("Allspot 다시 읽기: \(path) id=\(id) 오류=\(error) 항목=\(batch.count)") }
        if error == ENOENT || error == ENOTDIR {
            if parentPath != path { rescanDirectory(parentPath, depth: depth + 1) }
            return
        }
        guard error == 0 else { return }
        let newDirectories = index.applyListing(batch, to: id, dirPath: path)
            .filter { !Scanner.isExcluded($0.1, configuration.allExcludedPaths) }
        if !newDirectories.isEmpty {
            makeScanner().scan(newDirectories)
        }
    }

    private func rescanSubtree(_ path: String) {
        guard let id = index.lookup(path) else {
            rescanDirectory(path, depth: 0)
            return
        }
        // 지우고 새로 넣지 않고 달라진 것만 고친다. 뒤에서 하는 일이라 코어의 절반만 쓴다.
        let threads = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
        makeScanner(threadCount: threads).scan([(id, path)])
    }
}
