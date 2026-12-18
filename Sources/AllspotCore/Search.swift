import Foundation

public enum SortKey: String, Sendable {
    case name, path, size, modified
}

public struct SearchOutcome: Sendable {
    public let ids: [Int32]
    public let epoch: UInt64
    public let generation: UInt64
    public let elapsed: TimeInterval
    public let cancelled: Bool
}

extension FileIndex {
    /// 모든 CPU 코어로 나눠 훑어 조건에 맞는 id를 정렬해 돌려준다.
    /// external은 query.externalTerms 순서대로, 각 조건에 맞는 경로 목록들이다.
    public func search(_ query: CompiledQuery, sort: SortKey = .name, ascending: Bool = true, cancel: CancelToken? = nil,
                       external: [[ExternalMatch]] = []) -> SearchOutcome {
        let started = Date()
        return lock.read {
            let v = view()
            if !query.externalTerms.isEmpty {
                let words = (v.count + 63) / 64
                let bits = UnsafeMutablePointer<UnsafeMutablePointer<UInt64>>.allocate(capacity: query.externalTerms.count)
                for t in 0..<query.externalTerms.count {
                    bits[t] = .allocate(capacity: words)
                    bits[t].initialize(repeating: 0, count: words)
                    if t < external.count {
                        for match in external[t] {
                            for id in match.ids(epoch: layoutEpoch, resolve: idsLocked) {
                                bits[t][Int(id) >> 6] |= UInt64(1) << UInt64(Int(id) & 63)
                            }
                        }
                    }
                }
                query.externalBits = bits
            }
            defer {
                if let bits = query.externalBits {
                    for t in 0..<query.externalTerms.count { bits[t].deallocate() }
                    bits.deallocate()
                    query.externalBits = nil
                }
            }
            var ids: [Int32]
            var cancelled = false
            if query.isEmpty && sort == .name && nameOrderCoverage == v.count && deletedCount == 0 {
                // 검색어가 없고 지운 것도 없으면 이름 순서가 그대로 답이다.
                ids = nameOrder
            } else {
                // 1) 색인을 메모리에 놓인 순서(id 순)대로 훑어 맞는 것을 비트맵에 표시한다. 이름·경로가 이어져 있어 캐시가 잘 맞는다.
                let marks = Self.parallelMark(query: query, view: v, cancel: cancel, cancelled: &cancelled)
                defer { marks.bits.deallocate() }
                if cancelled {
                    ids = []
                } else {
                    // 2) 이름순으로 모은다. 미리 정렬해 둔 이름 순서를 따라가며 표시된 것만 집으므로 다시 정렬하지 않는다.
                    if nameOrderCoverage > 1 {
                        let covered = nameOrder.withUnsafeBufferPointer { order in
                            Self.collectInOrder(order, bits: marks.bits, limit: v.count)
                        }
                        var tail = Self.collect(bits: marks.bits, from: nameOrderCoverage, to: v.count)
                        tail.sort { v.keyLess($0, $1) }
                        ids = Self.merge(covered, tail, v)
                    } else {
                        ids = Self.collect(bits: marks.bits, from: 1, to: v.count)
                        ids.sort { v.keyLess($0, $1) }
                    }
                    // 3) 다른 기준이면 이름순을 유지한 채(안정 정렬) 그 기준으로 다시 늘어놓는다.
                    sortIds(&ids, by: sort, v)
                }
            }
            if query.ranksByRelevance && sort == .name && ascending && !cancelled {
                Self.rankByRelevance(&ids, query: query, view: v)
            }
            if !ascending { ids.reverse() }
            return SearchOutcome(ids: cancelled ? [] : ids, epoch: layoutEpoch, generation: generation,
                                 elapsed: Date().timeIntervalSince(started), cancelled: cancelled)
        }
    }

    /// id 1..<count 를 조각으로 나눠 모든 코어로 검사하고, 맞는 id의 비트를 켠 비트맵을 돌려준다(호출한 쪽이 해제한다).
    /// 조각 경계를 64의 배수로 맞춰 조각끼리 같은 낱말을 건드리지 않는다.
    static func parallelMark(query: CompiledQuery, view v: IndexView, cancel: CancelToken?, cancelled: inout Bool)
        -> (bits: UnsafeMutablePointer<UInt64>, words: Int) {
        let count = v.count
        let words = (count + 63) / 64
        let bits = UnsafeMutablePointer<UInt64>.allocate(capacity: max(words, 1))
        bits.initialize(repeating: 0, count: max(words, 1))
        guard count > 1 else { return (bits, words) }
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let chunkWords = max(256, words / (cores * 8) + 1)
        let chunks = (words + chunkWords - 1) / chunkWords
        let empty = query.isEmpty
        let flags = v.flags
        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
            var scratch = PathScratch()
            defer { scratch.free() }
            let lastWord = min(words, (chunk + 1) * chunkWords)
            var word = chunk * chunkWords
            while word < lastWord {
                if cancel?.isCancelled == true { return }
                let stopWord = min(lastWord, word + 128)
                while word < stopWord {
                    let base = word << 6
                    let end = min(count, base + 64)
                    var mask: UInt64 = 0
                    var id = max(base, 1)
                    while id < end {
                        if flags[id] & EntryFlag.deleted == 0 && (empty || query.matches(id, v, &scratch)) {
                            mask |= UInt64(1) << UInt64(id & 63)
                        }
                        id += 1
                    }
                    bits[word] = mask
                    word += 1
                }
            }
        }
        if cancel?.isCancelled == true { cancelled = true }
        return (bits, words)
    }

    /// 비트맵에서 from..<to 범위의 켜진 id를 id 순으로 모은다.
    static func collect(bits: UnsafeMutablePointer<UInt64>, from: Int, to: Int) -> [Int32] {
        guard from < to else { return [] }
        var total = 0
        let firstWord = from >> 6, lastWord = (to - 1) >> 6
        for w in firstWord...lastWord { total += bits[w].nonzeroBitCount }
        var out: [Int32] = []
        out.reserveCapacity(total)
        for w in firstWord...lastWord {
            var word = bits[w]
            while word != 0 {
                let id = w << 6 + word.trailingZeroBitCount
                if id >= from && id < to { out.append(Int32(id)) }
                word &= word - 1
            }
        }
        return out
    }

    /// 이름 순서(order)를 따라가며 비트가 켜진 id만 모은다. 조각마다 따로 모아 순서대로 이어 붙인다.
    static func collectInOrder(_ order: UnsafeBufferPointer<Int32>, bits: UnsafeMutablePointer<UInt64>, limit: Int) -> [Int32] {
        let count = order.count
        guard count > 0, let base = order.baseAddress else { return [] }
        let chunkSize = max(65_536, count / (ProcessInfo.processInfo.activeProcessorCount * 4))
        let chunks = (count + chunkSize - 1) / chunkSize
        let results = UnsafeMutablePointer<[Int32]>.allocate(capacity: chunks)
        results.initialize(repeating: [], count: chunks)
        defer {
            results.deinitialize(count: chunks)
            results.deallocate()
        }
        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
            let low = chunk * chunkSize, high = min(count, low + chunkSize)
            var hits = 0
            for i in low..<high {
                let id = Int(base[i])
                if id < limit && bits[id >> 6] & (UInt64(1) << UInt64(id & 63)) != 0 { hits += 1 }
            }
            guard hits > 0 else { return }
            var local: [Int32] = []
            local.reserveCapacity(hits)
            for i in low..<high {
                let id = Int(base[i])
                if id < limit && bits[id >> 6] & (UInt64(1) << UInt64(id & 63)) != 0 { local.append(Int32(id)) }
            }
            results[chunk] = local
        }
        var total = 0
        for c in 0..<chunks { total += results[c].count }
        var out: [Int32] = []
        out.reserveCapacity(total)
        for c in 0..<chunks { out.append(contentsOf: results[c]) }
        return out
    }

    /// 유사 검색 결과를 비슷한 순서(점수가 같으면 이름순)로 다시 늘어놓는다.
    static func rankByRelevance(_ ids: inout [Int32], query: CompiledQuery, view v: IndexView) {
        let count = ids.count
        guard count > 1 else { return }
        var scores = [Int32](repeating: 0, count: count)
        let chunkSize = 8192
        let chunks = (count + chunkSize - 1) / chunkSize
        ids.withUnsafeBufferPointer { idBuffer in
            scores.withUnsafeMutableBufferPointer { scoreBuffer in
                let idPointer = idBuffer.baseAddress!
                let scorePointer = scoreBuffer.baseAddress!
                DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                    var scratch = PathScratch()
                    defer { scratch.free() }
                    for i in (chunk * chunkSize)..<min(count, (chunk + 1) * chunkSize) {
                        scorePointer[i] = Int32(query.relevance(Int(idPointer[i]), v, &scratch))
                    }
                }
            }
        }
        // (점수, 이름 길이) 순으로 계수 정렬한다. 점수가 같으면 이름이 짧은 쪽(검색어와 더 가까운 쪽),
        // 그다음은 원래의 이름순(안정 정렬). 결과가 수백만 개여도 비교 정렬보다 훨씬 빠르다.
        let lengthBuckets = 256
        let bucketCount = 1024 * lengthBuckets
        var starts = [Int32](repeating: 0, count: bucketCount + 1)
        var keys = [Int32](repeating: 0, count: count)
        for i in 0..<count {
            let key = Int(min(scores[i], 1023)) * lengthBuckets + min(Int(v.keyLen[Int(ids[i])]), lengthBuckets - 1)
            keys[i] = Int32(key)
            starts[key + 1] += 1
        }
        for b in 0..<bucketCount { starts[b + 1] += starts[b] }
        var sorted = [Int32](repeating: 0, count: count)
        for i in 0..<count {
            let key = Int(keys[i])
            sorted[Int(starts[key])] = ids[i]
            starts[key] += 1
        }
        ids = sorted
    }

    /// 경로 목록을 id로 바꾼다. 같은 폴더의 파일이 많으므로 폴더 id와 폴더별 이름표를 만들어 두고 쓴다.
    func idsLocked(paths: [String]) -> [Int32] {
        var directories: [Substring: Int32] = ["": 0]
        /// 폴더 id → (이름 → 항목 id). 정규화한 키는 앞에 \0을 붙여 같은 표에 넣는다.
        var children: [Int32: [String: Int32]] = [:]
        func child(_ parent: Int32, _ name: Substring) -> Int32? {
            if children[parent] == nil {
                var map: [String: Int32] = [:]
                forEachChildLocked(parent) { c in
                    let i = Int(c)
                    let exact = String(decoding: UnsafeBufferPointer(start: nameBytes.pointer + Int(nameStart[i]), count: Int(nameLen[i])), as: UTF8.self)
                    let key = "\0" + String(decoding: UnsafeBufferPointer(start: nameBytes.pointer + Int(keyStart[i]), count: Int(keyLen[i])), as: UTF8.self)
                    if map[exact] == nil { map[exact] = c }
                    if map[key] == nil { map[key] = c }
                }
                children[parent] = map
            }
            let map = children[parent]!
            if let id = map[String(name)] { return id }
            return map["\0" + String(decoding: TextKey.key(String(name)), as: UTF8.self)]
        }
        func resolve(_ path: Substring) -> Int32? {
            if let known = directories[path] { return known }
            guard let slash = path.lastIndex(of: "/") else { return nil }
            guard let parent = resolve(path[..<slash]), let id = child(parent, path[path.index(after: slash)...]) else { return nil }
            directories[path] = id
            return id
        }
        var ids: [Int32] = []
        ids.reserveCapacity(paths.count)
        for path in paths {
            let full = Substring(path)
            guard let slash = full.lastIndex(of: "/") else { continue }
            if let parent = resolve(full[..<slash]), let id = child(parent, full[full.index(after: slash)...]) {
                ids.append(id)
            }
        }
        return ids
    }

    /// 이름순으로 들어온 ids를 sort 기준으로 다시 늘어놓는다. 기준 값이 같은 것끼리는 이름순이 유지된다.
    func sortIds(_ ids: inout [Int32], by sort: SortKey, _ v: IndexView) {
        let signBit = UInt64(1) << 63
        switch sort {
        case .name:
            break
        case .size:
            Self.stableSort(&ids) { UInt64(bitPattern: v.size[$0]) ^ signBit }
        case .modified:
            Self.stableSort(&ids) { UInt64(bitPattern: v.mtime[$0]) ^ signBit }
        case .path:
            // 폴더 트리를 이름순으로 내려가는 차례대로: 폴더의 내용이 모여 있고, 하위 폴더는 부모 바로 뒤에 온다.
            let ranks = directoryRanksLocked(v)
            Self.stableSort(&ids) { UInt64(UInt32(bitPattern: ranks[Int(v.parent[$0])])) }
        }
    }

    private struct SortPair {
        var key: UInt64
        var id: Int32
    }

    /// ids를 key 오름차순으로 안정 정렬한다(기수 정렬). 수백만 개도 비교 정렬보다 수십 배 빠르다.
    /// 작업 공간은 mmap으로 잡아 끝나면 바로 시스템에 돌려준다.
    static func stableSort(_ ids: inout [Int32], key: (Int) -> UInt64) {
        let n = ids.count
        guard n > 1 else { return }
        var source = RawArray<SortPair>(capacity: n), target = RawArray<SortPair>(capacity: n)
        source.resizeUninitialized(n)
        target.resizeUninitialized(n)
        var counts = [Int](repeating: 0, count: 8 * 256)
        counts.withUnsafeMutableBufferPointer { c in
            for i in 0..<n {
                let k = key(Int(ids[i]))
                source.pointer[i] = SortPair(key: k, id: ids[i])
                for byte in 0..<8 { c[byte << 8 + Int((k >> UInt64(byte << 3)) & 0xFF)] += 1 }
            }
            for byte in 0..<8 {
                let bucket = c.baseAddress! + byte << 8
                // 모든 값의 이 바이트가 같으면 건너뛴다.
                if (0..<256).contains(where: { bucket[$0] == n }) { continue }
                var sum = 0
                for value in 0..<256 {
                    let count = bucket[value]
                    bucket[value] = sum
                    sum += count
                }
                let shift = UInt64(byte << 3)
                let from = source.pointer, to = target.pointer
                for i in 0..<n {
                    let value = Int((from[i].key >> shift) & 0xFF)
                    to[bucket[value]] = from[i]
                    bucket[value] += 1
                }
                swap(&source, &target)
            }
        }
        ids.withUnsafeMutableBufferPointer { out in
            let from = source.pointer
            for i in 0..<n { out[i] = from[i].id }
        }
    }

    /// 디렉터리마다 "트리를 이름순으로 내려가며 만난 차례"를 적은 표(자리 수는 v.count, 디렉터리가 아닌 자리는 뜻이 없다).
    func directoryRanksLocked(_ v: IndexView) -> RawArray<Int32> {
        let directoryMask = EntryFlag.directory | EntryFlag.deleted
        // 1) 디렉터리를 이름순으로 모은다.
        var directories: [Int32] = []
        for id in nameOrder where Int(id) < v.count && v.flags[Int(id)] & directoryMask == EntryFlag.directory { directories.append(id) }
        var tail: [Int32] = []
        if nameOrderCoverage < v.count {
            for i in max(1, nameOrderCoverage)..<v.count where v.flags[i] & directoryMask == EntryFlag.directory { tail.append(Int32(i)) }
        }
        tail.sort { v.keyLess($0, $1) }
        directories = Self.merge(directories, tail, v)
        // 2) 부모별로 묶는다(안정 정렬이라 묶음 안은 이름순 그대로).
        Self.stableSort(&directories) { UInt64(UInt32(bitPattern: v.parent[$0])) }
        // 3) 자리마다: 아직 안 들른 디렉터리는 자식 묶음의 시작 위치(없으면 -1), 들른 뒤에는 차례.
        let slots = RawArray<Int32>(capacity: v.count)
        slots.resizeUninitialized(v.count)
        memset(slots.pointer, 0xFF, v.count * MemoryLayout<Int32>.stride)
        var previous: Int32 = -2
        for (k, directory) in directories.enumerated() {
            let parent = v.parent[Int(directory)]
            if parent != previous, parent >= 0 {
                slots[Int(parent)] = Int32(k)
                previous = parent
            }
        }
        var rank: Int32 = 1
        var stack: [(position: Int, parent: Int32)] = []
        if v.count > 0 {
            let group = slots[0]
            slots[0] = 0
            if group >= 0 { stack.append((Int(group), 0)) }
        }
        while let top = stack.last {
            guard top.position < directories.count, v.parent[Int(directories[top.position])] == top.parent else {
                stack.removeLast()
                continue
            }
            stack[stack.count - 1].position += 1
            let directory = directories[top.position]
            let group = slots[Int(directory)]
            slots[Int(directory)] = rank
            rank += 1
            if group >= 0 { stack.append((Int(group), directory)) }
        }
        return slots
    }
}
