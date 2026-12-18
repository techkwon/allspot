import AllspotCore
import Foundation

// 사용법:
//   allspot-cli bench <폴더> [검색어...]   폴더를 훑고 검색 속도를 잰다(저장·불러오기 왕복도 확인)
//   allspot-cli watch <폴더>              파일을 만들고 지우며 실시간 반영을 확인한다
//   allspot-cli fuzzy <빈 폴더>           유사 검색·초성·결과 내 검색을 확인한다
//   allspot-cli cache [검색어...]         앱이 저장한 실제 색인으로 일반·유사 검색 속도를 잰다
//   allspot-cli list <검색어>             앱이 저장한 실제 색인에서 찾은 전체 경로를 찍는다
//   allspot-cli resync <저장본 복사본>     저장본 복사본을 디스크와 맞추는 시간과 색인 크기 변화를 잰다
//   allspot-cli content [검색어...]       실제 색인으로 문서 내용 색인을 만들고 content:·tag: 등을 시험한다
//   allspot-cli docs                      형식마다 시험 문서를 만들어 본문 꺼내기·비밀 파일·후보 규칙을 확인한다
//   allspot-cli worker <도우미> <문서...>  문서 읽기 도우미가 죽거나 엉뚱한 것을 내보내도 버티는지 확인한다

func printResults(_ index: FileIndex, _ outcome: SearchOutcome, limit: Int = 8) {
    for id in outcome.ids.prefix(limit) {
        if let info = index.info(id, epoch: outcome.epoch) { print("   \(info.isDirectory ? "📁" : "  ") \(info.fullPath)") }
    }
}

func run(_ index: FileIndex, _ text: String, sort: SortKey = .name) -> SearchOutcome? {
    do {
        let query = try CompiledQuery.compile(text)
        let outcome = index.search(query, sort: sort)
        print(String(format: "검색 %-28@ %9d개  %7.1f ms", "\"\(text)\"" as NSString, outcome.ids.count, outcome.elapsed * 1000))
        return outcome
    } catch {
        print("검색 \"\(text)\" 오류: \(error)")
        return nil
    }
}

func bench(_ root: String, _ queries: [String]) {
    let cache = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("allspot-bench-\(getpid()).bin")
    let configuration = IndexConfiguration(roots: [root], excludedPaths: IndexConfiguration.defaultExcludedPaths)
    let controller = IndexController(configuration: configuration, cacheURL: cache)
    let done = DispatchSemaphore(value: 0)
    let started = Date()
    controller.onStatus = { status in
        if case .ready(let n) = status {
            print(String(format: "색인 완료: %d개, %.2f초", n, Date().timeIntervalSince(started)))
            done.signal()
        }
    }
    controller.start()
    done.wait()
    let index = controller.index
    let queries = queries.isEmpty ? ["", "a", "readme", "*.pdf", "ext:jpg;png", "size:>100mb", "dm:today", "users/ swift", "!e", "regex:^img_\\d+"] : queries
    for q in queries {
        if let outcome = run(index, q) { printResults(index, outcome, limit: 3) }
    }
    for sort in [SortKey.path, .size, .modified] {
        _ = run(index, "a", sort: sort)
    }
    controller.save(wait: true)
    let reloaded = FileIndex()
    let t = Date()
    let eventId = reloaded.load(from: cache, expectedConfigHash: configuration.stableHash)
    print(String(format: "저장본 불러오기: %@, %d개, %.0f ms", eventId != nil ? "성공" : "실패", reloaded.liveCount, Date().timeIntervalSince(t) * 1000))
    if let a = run(index, "readme"), let b = run(reloaded, "readme") {
        print("불러온 색인 결과 일치: \(a.ids.count == b.ids.count ? "예" : "아니오 \(a.ids.count) vs \(b.ids.count)")")
    }
    try? FileManager.default.removeItem(at: cache)
}

/// 앱이 저장한 실제 색인을 불러와 검색 속도를 잰다. 각 검색어는 일반·유사 두 가지로 잰다.
func cacheBench(_ queries: [String]) {
    let defaults = UserDefaults(suiteName: "com.techkwon.allspot")
    let excluded = defaults?.stringArray(forKey: "excludedPaths") ?? IndexConfiguration.defaultExcludedPaths
    let configuration = IndexConfiguration(roots: ["/"], excludedPaths: excluded)
    let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Allspot/index.v2.bin")
    let index = FileIndex()
    guard index.load(from: cache, expectedConfigHash: configuration.stableHash) != nil else {
        print("저장본을 불러오지 못함: \(cache.path)")
        return
    }
    print("저장본 \(index.liveCount)개")
    for q in queries {
        for fuzzy in [false, true] {
            guard let query = try? CompiledQuery.compile(q, fuzzy: fuzzy) else { continue }
            var best = Double.infinity
            var count = 0
            for _ in 0..<3 {
                let outcome = index.search(query)
                best = min(best, outcome.elapsed * 1000)
                count = outcome.ids.count
            }
            print(String(format: "%@ %-20@ %8d개  %7.1f ms", fuzzy ? "유사" : "일반", "\"\(q)\"" as NSString, count, best))
        }
    }
    // 정렬 기준별 속도(결과가 많은 검색어와 적은 검색어)
    for (q, sort) in [("", SortKey.size), ("a", .path), ("a", .size), ("a", .modified), ("readme", .path), ("readme", .size), ("보고서", .path)] {
        guard let query = try? CompiledQuery.compile(q) else { continue }
        let outcome = index.search(query, sort: sort)
        // 순서가 맞는지 앞에서부터 2만 개를 직접 확인한다(경로순은 폴더 낱말을 하나씩 견줘 본다).
        func key(_ text: String) -> [UInt8] { Array(text.precomposedStringWithCanonicalMapping.lowercased().utf8) }
        let infos = outcome.ids.prefix(20_000).compactMap { index.info($0, epoch: outcome.epoch) }
        var ordered = true
        for (a, b) in zip(infos, infos.dropFirst()) {
            switch sort {
            case .size: if a.size > b.size || (a.size == b.size && key(b.name).lexicographicallyPrecedes(key(a.name))) { ordered = false }
            case .modified: if a.modified > b.modified { ordered = false }
            case .path:
                let pa = a.parentPath.split(separator: "/").map { key(String($0)) }, pb = b.parentPath.split(separator: "/").map { key(String($0)) }
                if pa == pb {
                    if key(b.name).lexicographicallyPrecedes(key(a.name)) { ordered = false }
                } else if pb.lexicographicallyPrecedes(pa, by: { $0.lexicographicallyPrecedes($1) }) {
                    ordered = false
                }
            case .name: break
            }
        }
        print(String(format: "정렬 %@ %-14@ %8d개  %7.1f ms  순서 %@", sort.rawValue as NSString, "\"\(q)\"" as NSString, outcome.ids.count,
                     outcome.elapsed * 1000, ordered ? "✓" : "✗"))
    }
}

/// 앱이 저장한 실제 색인에서 검색해 전체 경로를 한 줄에 하나씩 찍는다.
func cacheList(_ text: String) {
    let defaults = UserDefaults(suiteName: "com.techkwon.allspot")
    let excluded = defaults?.stringArray(forKey: "excludedPaths") ?? IndexConfiguration.defaultExcludedPaths
    let configuration = IndexConfiguration(roots: ["/"], excludedPaths: excluded)
    let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Allspot/index.v2.bin")
    let index = FileIndex()
    guard index.load(from: cache, expectedConfigHash: configuration.stableHash) != nil,
          let query = try? CompiledQuery.compile(text) else { return }
    let outcome = index.search(query)
    for id in outcome.ids {
        if let info = index.info(id, epoch: outcome.epoch) { print(info.fullPath) }
    }
}

/// 앱이 저장한 실제 색인으로 한글 문서 내용 색인을 (임시 저장본에) 만들고, 내용·메타데이터 검색을 해 본다.
func cacheContent(_ queries: [String]) {
    let defaults = UserDefaults(suiteName: "com.techkwon.allspot")
    let excluded = defaults?.stringArray(forKey: "excludedPaths") ?? IndexConfiguration.defaultExcludedPaths
    let configuration = IndexConfiguration(roots: ["/"], excludedPaths: excluded)
    let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Allspot/index.v2.bin")
    let index = FileIndex()
    guard index.load(from: cache, expectedConfigHash: configuration.stableHash) != nil else { return }
    let contentCache = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("allspot-content-test.bin")
    let indexer = ContentIndexer(fileIndex: index, cacheURL: contentCache)
    let started = Date()
    indexer.onStatus = { status in
        if !status.isRunning {
            print(String(format: "내용 색인: %d/%d개, 클라우드 전용 %d개 건너뜀 (%.1f초)", status.indexed, status.total, status.cloudSkipped, Date().timeIntervalSince(started)))
        }
    }
    indexer.start()
    indexer.waitUntilIdle()
    let searcher = ExternalSearcher(content: indexer.content)
    for text in queries {
        do {
            let query = try CompiledQuery.compile(text)
            let t = Date()
            let external = query.externalTerms.map { searcher.matches(for: $0, cancel: nil) }
            let outcome = index.search(query, external: external)
            print(String(format: "검색 %-30@ %7d개  %7.1f ms (밖에서 구한 경로 %@)", "\"\(text)\"" as NSString, outcome.ids.count,
                         Date().timeIntervalSince(t) * 1000, external.map { String($0.reduce(0) { $0 + $1.paths.count }) }.joined(separator: ", ")))
            printResults(index, outcome, limit: 3)
        } catch {
            print("검색 \"\(text)\" 오류: \(error)")
        }
    }
}

func watch(_ root: String) {
    let fm = FileManager.default
    let base = URL(fileURLWithPath: root).resolvingSymlinksInPath().appendingPathComponent("allspot-watch-\(getpid())")
    try? fm.createDirectory(at: base.appendingPathComponent("sub/deep"), withIntermediateDirectories: true)
    fm.createFile(atPath: base.appendingPathComponent("sub/" + "첫번째파일.txt".decomposedStringWithCanonicalMapping).path, contents: Data("x".utf8))
    // 저장본을 쓰게 해서, 저장 뒤 파일을 비춰 쓰는 색인에서도 실시간 반영이 되는지 본다.
    let cache = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("allspot-watch-\(getpid()).bin")
    defer { try? fm.removeItem(at: cache) }
    let controller = IndexController(configuration: IndexConfiguration(roots: [base.path], excludedPaths: []), cacheURL: cache)
    let ready = DispatchSemaphore(value: 0)
    controller.onStatus = { if case .ready = $0 { ready.signal() } }
    controller.start()
    ready.wait()
    controller.save(wait: true)
    let index = controller.index

    func expect(_ query: String, _ count: Int, _ label: String) -> Bool {
        for _ in 0..<40 {
            let outcome = index.search(try! CompiledQuery.compile(query))
            if outcome.ids.count == count { print("  ✓ \(label)"); return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        let outcome = index.search(try! CompiledQuery.compile(query))
        print("  ✗ \(label): \"\(query)\" 결과 \(outcome.ids.count)개(기대 \(count)개)")
        return false
    }

    var ok = expect("첫번째", 1, "처음 훑기에서 한글(NFD/NFC) 파일 찾기")
    fm.createFile(atPath: base.appendingPathComponent("sub/deep/newfile-alpha.md").path, contents: Data())
    ok = expect("newfile-alpha", 1, "새 파일 생성 반영") && ok
    try? fm.createDirectory(at: base.appendingPathComponent("brand/new/dir"), withIntermediateDirectories: true)
    fm.createFile(atPath: base.appendingPathComponent("brand/new/dir/inside.txt").path, contents: Data())
    ok = expect("inside.txt", 1, "새 폴더 트리 반영") && ok
    try? fm.moveItem(at: base.appendingPathComponent("sub/deep/newfile-alpha.md"), to: base.appendingPathComponent("sub/renamed-beta.md"))
    ok = expect("newfile-alpha", 0, "이름 바꾼 옛 이름 사라짐") && ok
    ok = expect("renamed-beta", 1, "이름 바꾼 새 이름 나타남") && ok
    try? fm.removeItem(at: base.appendingPathComponent("brand"))
    ok = expect("inside.txt", 0, "폴더 삭제 반영") && ok
    ok = expect("path:sub/deep", 1, "경로 검색") && ok
    // 다시 맞추기: 몇 번을 다시 읽어도 색인이 불어나지 않고, 그 사이 바뀐 것만 반영된다.
    controller.waitUntilIdle()
    let slots = index.slotCount, live = index.liveCount
    controller.resync(base.path)
    controller.resync(base.path)
    let unchanged = index.slotCount == slots && index.liveCount == live
    print("  \(unchanged ? "✓" : "✗") 바뀐 게 없으면 다시 맞춰도 색인이 그대로 (\(slots) → \(index.slotCount))")
    ok = unchanged && ok
    try? fm.createDirectory(at: base.appendingPathComponent("resync/a/b"), withIntermediateDirectories: true)
    for name in ["one.txt", "two.txt", "three.txt"] {
        fm.createFile(atPath: base.appendingPathComponent("resync/a/b/" + name).path, contents: Data())
    }
    try? fm.removeItem(at: base.appendingPathComponent("sub/renamed-beta.md"))
    fm.createFile(atPath: base.appendingPathComponent("sub/deep/grown.bin").path, contents: Data(count: 4096))
    controller.resync(base.path)
    func count(_ query: String) -> Int { index.search(try! CompiledQuery.compile(query)).ids.count }
    let synced = count("three.txt") == 1 && count("path:resync/a/b") == 4 && count("renamed-beta") == 0 && count("grown.bin size:4096") == 1
    print("  \(synced ? "✓" : "✗") 다시 맞추면 새 폴더 트리·삭제·크기 변경이 바로 반영")
    ok = synced && ok
    let grown = index.slotCount - slots
    print("  \(grown <= 8 ? "✓" : "✗") 늘어난 자리는 새로 생긴 항목만큼 (\(grown)개)")
    ok = grown <= 8 && ok
    try? fm.removeItem(at: base)
    print(ok ? "실시간 반영 확인: 모두 통과" : "실시간 반영 확인: 실패 있음")
    exit(ok ? 0 : 1)
}

func fuzzyTest(_ root: String) {
    let fm = FileManager.default
    let base = URL(fileURLWithPath: root).appendingPathComponent("allspot-fuzzy-\(getpid())")
    let names = ["report.pdf", "annual-report-2026.pdf", "rpt.txt", "보고서.hwp", "2026 학교 보고서 최종.hwpx", "보고 자료.txt",
                 "수업계획서.docx", "photo_IMG_1234.jpg", "README.md", "readme-old.txt", "Allspot.app", "spotlight.txt"]
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    for name in names {
        // 맥에서 흔한 NFD(자모 분리) 이름도 섞는다.
        let stored = name.hasPrefix("보고서") ? name.decomposedStringWithCanonicalMapping : name
        fm.createFile(atPath: base.appendingPathComponent(stored).path, contents: Data())
    }
    let controller = IndexController(configuration: IndexConfiguration(roots: [base.path], excludedPaths: []), cacheURL: nil)
    let ready = DispatchSemaphore(value: 0)
    controller.onStatus = { if case .ready = $0 { ready.signal() } }
    controller.start()
    ready.wait()
    let index = controller.index
    var ok = true
    func check(_ text: String, fuzzy: Bool, _ expected: [String], exact: Bool = false) {
        let query = try! CompiledQuery.compile(text, fuzzy: fuzzy)
        let outcome = index.search(query)
        let got = outcome.ids.compactMap { index.info($0, epoch: outcome.epoch)?.name.precomposedStringWithCanonicalMapping }
            .filter { !$0.hasPrefix("allspot-fuzzy") }
        let pass = exact ? got == expected : Array(got.prefix(expected.count)) == expected
        if !pass { ok = false }
        print("  \(pass ? "✓" : "✗") \(fuzzy ? "유사" : "일반") \"\(text)\" → \(got)")
    }
    check("ㅂㄱㅅ", fuzzy: false, ["보고서.hwp", "2026 학교 보고서 최종.hwpx"], exact: true)
    check("보ㄱㅅ", fuzzy: false, ["보고서.hwp", "2026 학교 보고서 최종.hwpx"], exact: true)
    check("repotr", fuzzy: true, ["report.pdf", "annual-report-2026.pdf"])
    check("rport", fuzzy: true, ["report.pdf", "annual-report-2026.pdf"])
    check("rptpdf", fuzzy: true, ["report.pdf"])
    check("보고소", fuzzy: true, ["보고서.hwp"])
    check("수업게획서", fuzzy: true, ["수업계획서.docx"])
    check("readme", fuzzy: true, ["README.md", "readme-old.txt"])
    check("~repotr ext:pdf", fuzzy: false, ["report.pdf", "annual-report-2026.pdf"], exact: true)
    check("repotr", fuzzy: false, [], exact: true)
    // 검색 내 검색: 앞 검색어와 새 검색어를 모두 만족
    let refined = try! CompiledQuery.compile(segments: [("report", false), ("2026", false)])
    let outcome = index.search(refined)
    let names2 = outcome.ids.compactMap { index.info($0, epoch: outcome.epoch)?.name }
    let refineOk = names2 == ["annual-report-2026.pdf"]
    if !refineOk { ok = false }
    print("  \(refineOk ? "✓" : "✗") 검색 내 검색 report → 2026 → \(names2)")
    try? fm.removeItem(at: base)
    print(ok ? "유사 검색 확인: 모두 통과" : "유사 검색 확인: 실패 있음")
    exit(ok ? 0 : 1)
}

/// 가벼운 정규식 매처가 NSRegularExpression(대소문자 무시)과 같은 답을 내는지 무작위 패턴으로 대조한다.
func regexTest() {
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    func next(_ n: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(n))
    }
    func pick(_ items: [String]) -> String { items[next(items.count)] }
    let literals = ["a", "b", "c", "A", "B", "0", "1", "9", "_", "-", " ", "/", "x", ",", "\\.", "\\-", "\\[", "\\$", "\\+",
                    "가", "한", "힣", "ㄱ", "日", "あ", "ー", "보고", "カ"]
    let classes = ["[abc]", "[a-c]", "[^a-c]", "[A-C]", "[^A-C0-9]", "[\\d_]", "[^\\w]", "[a.,]", "[0-9a-f]", "[\\s\\-]", "[^\\d]",
                   "[\\W]", "[^\\S]", "[x\\.]", "[b-b]", "[^_]",
                   "[가-힣]", "[^가-힣]", "[ㄱ-ㅎ가-힣a-z]", "[한글\\d]", "[^\\w한]", "[一-龥]", "[ぁ-んァ-ヶ]", "[^a가]", "[\\D가-나]", "[\\s日]",
                   "[^/]", "[/!#%]", "[()*+?|]", "[;<=>@~'\"]", "[^/.]", "[a/_]", "[^\\w/]"]
    let shorthands = ["\\d", "\\D", "\\w", "\\W", "\\s", "\\S", "."]
    let quantifiers = ["", "", "", "", "*", "+", "?", "{2}", "{1,3}", "{2,}", "{0,2}", "*?", "+?", "??", "{1,2}?"]
    // 반복되는 묶음 안에는 끝없는 반복을 넣지 않는다. 겹친 반복은 기준인 NSRegularExpression이 끝나지 않을 만큼 느려진다.
    let boundedQuantifiers = ["", "", "", "?", "{2}", "{1,2}"]
    func sequence(_ depth: Int, _ bounded: Bool = false) -> String {
        let quantifiers = bounded ? boundedQuantifiers : quantifiers
        var out = ""
        for _ in 0..<(1 + next(4)) {
            switch next(12) {
            case 0: out += "^"
            case 1: out += "$"
            case 2, 3: out += pick(classes) + pick(quantifiers)
            case 4, 5: out += pick(shorthands) + pick(quantifiers)
            case 6 where depth < 2:
                // 빈 글과도 맞는 묶음에 게으른 끝없는 반복((?:a?)*? 꼴)을 붙이면 ICU가 끝나지 않으므로 묶음에는 붙이지 않는다.
                let q = pick(quantifiers.filter { !["*?", "+?", "{2,}"].contains($0) })
                out += (next(2) == 0 ? "(" : "(?:") + alternation(depth + 1, bounded || !q.isEmpty) + ")" + q
            default: out += pick(literals) + pick(quantifiers)
            }
        }
        return out
    }
    func alternation(_ depth: Int, _ bounded: Bool = false) -> String {
        var parts = [sequence(depth, bounded)]
        while next(4) == 0 { parts.append(next(8) == 0 ? "" : sequence(depth, bounded)) }
        return parts.joined(separator: "|")
    }
    let plain = Array("abcABC019_-. /x,[$+/!#%()*?|;<=>@~'\"가나한힣글ㄱㅎ日本あカー보고")
    let odd = ["é", "ſ", "\u{212A}", "\t", "ı", "İ", "ǆ", "１", "\u{3000}", "·", "가".decomposedStringWithCanonicalMapping, "😀", "Ａ", "々", "\u{2028}", "ㆍ"]
    func text() -> String {
        var out = ""
        for _ in 0..<next(9) { out += next(40) == 0 ? pick(odd) : String(plain[next(plain.count)]) }
        return out
    }
    let trace = ProcessInfo.processInfo.environment["ALLSPOT_REGEX_TRACE"] != nil
    var ok = true
    var compared = 0, fast = 0, patterns = 0, undecided = 0
    var scratch = FastRegex.Scratch()
    defer { scratch.free() }
    func compare(_ pattern: String, _ regex: NSRegularExpression, _ matcher: FastRegex, _ sample: String) {
        let bytes = Array(sample.utf8)
        let got = bytes.withUnsafeBufferPointer { buffer -> Bool? in
            // 빈 글도 유효한 주소로 넘긴다.
            var zero: UInt8 = 0
            return buffer.baseAddress.map { matcher.matches($0, bytes.count, &scratch) } ?? matcher.matches(&zero, 0, &scratch)
        }
        guard let got else { undecided += 1; return }
        let ns = sample as NSString
        let expected = regex.rangeOfFirstMatch(in: sample, range: NSRange(location: 0, length: ns.length)).location != NSNotFound
        compared += 1
        if got != expected {
            if ok { print("  ✗ /\(pattern)/ 와 \"\(sample)\": 가벼운 매처 \(got), 기준 \(expected)") }
            ok = false
        }
    }
    for _ in 0..<6000 {
        let pattern = alternation(0)
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
        patterns += 1
        guard let matcher = FastRegex.compile(pattern) else { continue }
        fast += 1
        for _ in 0..<40 {
            let sample = text()
            if trace { FileHandle.standardError.write("\(pattern)\t\(sample)\n".data(using: .utf8)!) }
            compare(pattern, regex, matcher, sample)
        }
    }
    print("  \(ok ? "✓" : "✗") 무작위 패턴 \(patterns)개 중 \(fast)개를 가벼운 매처가 맡음, \(compared)번 대조(판단 보류 \(undecided)번)")
    if fast * 10 < patterns * 8 || compared < 100_000 { ok = false; print("  ✗ 대조한 양이 너무 적음") }

    // 자주 쓰는 꼴은 꼭 맡아야 하고, 뜻을 보장할 수 없는 꼴은 맡지 않아야 한다.
    let must: [(String, [String], [String])] = [
        ("^\\d{4}-\\d{2}", ["2026-01 회의.txt", "1999-12"], ["a2026-01", "202-01", "2026_01"]),
        ("^img_\\d+", ["img_0001.png", "IMG_7.jpg"], ["img_.png", "ximg_1"]),
        ("\\.(jpe?g|png)$", ["a.jpg", "b.JPEG", "c.png"], ["a.jpg.txt", "png", "a.jpgg"]),
        ("^[a-f0-9]{8}$", ["deadbeef", "0123ABCD"], ["deadbee", "deadbeefs", "ghijklmn"]),
        ("backup( copy)?\\.zip", ["backup.zip", "my backup copy.zip"], ["backup  copy.zip", "backupzip"]),
        ("^$", [""], ["a"]),
        ("v\\d+\\.\\d+", ["app-v1.20.dmg"], ["v1", "v.2"]),
        ("/node_modules/[^/]+$", ["/a/node_modules/x", "/Node_Modules/y.js"], ["/a/node_modules/x/y", "/a/node_modules/", "node_modules/x"]),
        ("^/users/[^/]+/documents/.*\\.pdf$", ["/users/me/documents/a/b.pdf"], ["/users/documents/a.pdf", "/x/users/me/documents/a.pdf"]),
        ("/\\d{4}/\\d{2}/", ["/a/2026/01/b"], ["/a/2026/1/b", "/a/20261/01/"]),
        ("[가-힣]+\\d{4}", ["보고서2026.hwp", "a회의0001"], ["보고서 2026", "report2026", "보고서202"]),
        ("^보고서\\s?\\(\\d+\\)", ["보고서(2).hwp", "보고서 (10)"], ["새 보고서(2)", "보고서()"]),
        ("^\\w+$", ["한글abc_1", "日本語"], ["한글 abc", "a-b", ""]),
        ("^[^가-힣]+$", ["report.pdf", "日本"], ["보고서.pdf", ""]),
        ("(계획|보고)서.*\\.hwpx?$", ["2026 수업계획서 최종.hwp", "보고서.HWPX"], ["계획.hwp", "보고서.hwp.bak"]),
    ]
    for (pattern, yes, no) in must {
        guard let matcher = FastRegex.compile(pattern), let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            ok = false
            print("  ✗ /\(pattern)/ 를 맡지 못함")
            continue
        }
        var pass = true
        for (samples, want) in [(yes, true), (no, false)] {
            for sample in samples {
                compare(pattern, regex, matcher, sample)
                let ns = sample as NSString
                if (regex.rangeOfFirstMatch(in: sample, range: NSRange(location: 0, length: ns.length)).location != NSNotFound) != want { pass = false }
            }
        }
        if !pass { ok = false }
        print("  \(pass && ok ? "✓" : "✗") /\(pattern)/")
    }
    let mustNot = ["a(?=b)", "(a)\\1", "\\bword\\b", "a*+", "\\p{L}+", "é+", "[a-힣]", "１", "[가-\u{D7FF}]", "[[:alpha:]]", "(?i)a", "a{2", "[a-]", "\\x41", "[a&&b]"]
    let taken = mustNot.filter { FastRegex.compile($0) != nil }
    if !taken.isEmpty { ok = false }
    print("  \(taken.isEmpty ? "✓" : "✗") 보장할 수 없는 문법 \(mustNot.count)개는 맡지 않음 \(taken)")
    print(ok ? "정규식 대조 확인: 모두 통과" : "정규식 대조 확인: 실패 있음")
    exit(ok ? 0 : 1)
}


/// 저장본 복사본을 앱처럼(읽기 전용이 아니게) 열어 디스크와 맞추는 데 걸리는 시간과 색인 크기 변화를 잰다.
func resyncBench(_ cachePath: String) {
    let controller = IndexController(configuration: IndexController.appConfiguration(), cacheURL: URL(fileURLWithPath: cachePath))
    let ready = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var signalled = false
    controller.onStatus = { status in
        if case .ready(let n) = status, !signalled { signalled = true; print("불러옴: \(n)개"); ready.signal() }
    }
    let started = Date()
    controller.start()
    ready.wait()
    let index = controller.index
    let slots = index.slotCount
    controller.waitUntilIdle()
    print(String(format: "시작 직후 따라잡기: %.1f초, 자리 %d → %d, 살아 있는 항목 %d", Date().timeIntervalSince(started), slots, index.slotCount, index.liveCount))
    for round in 1...2 {
        let t = Date(), before = index.slotCount
        controller.resync("/")
        print(String(format: "전체 다시 맞추기 %d회차: %.1f초, 자리 %d → %d, 살아 있는 항목 %d", round, Date().timeIntervalSince(t), before, index.slotCount, index.liveCount))
    }
}

let args = CommandLine.arguments
if args.count == 2 && args[1] == "docs" { docsTest() }
if args.count == 2 && args[1] == "regex" { regexTest() }
guard args.count >= 3 else {
    print("사용법: allspot-cli bench <폴더> [검색어...] | allspot-cli watch <폴더> | allspot-cli fuzzy <폴더> | allspot-cli docs | allspot-cli regex")
    exit(2)
}
switch args[1] {
case "bench": bench(args[2], Array(args.dropFirst(3)))
case "watch": watch(args[2])
case "fuzzy": fuzzyTest(args[2])
case "cache": cacheBench(Array(args.dropFirst(2)))
case "list": cacheList(args[2])
case "resync": resyncBench(args[2])
case "content": cacheContent(Array(args.dropFirst(2)))
case "docs": docsTest()
case "worker":
    // 문서 읽기 도우미가 죽거나 엉뚱한 것을 내보내도 앱 쪽이 버티는지
    let paths = Array(args.dropFirst(3))
    for tool in ["/usr/bin/true", "/usr/bin/yes", args[2]] {
        let t = Date()
        let n = ContentWorker.run(worker: URL(fileURLWithPath: tool), paths: paths, includeCloud: false) { i, keys in
            print("  \(i): \(keys.map { "본문 \($0.body.count)바이트" } ?? "못 읽음")")
        }
        print("\(tool): \(n)/\(paths.count)개 받음, \(Int(Date().timeIntervalSince(t) * 1000))ms")
    }
default: print("알 수 없는 명령: \(args[1])"); exit(2)
}
