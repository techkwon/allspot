import Foundation

/// 자주 쓰는 정규식 문법만 아는 가벼운 매처. 이름 수백만 개에 NSRegularExpression을 돌리면
/// 이름마다 문자열 객체를 만들어야 해서 느리다. 여기서는 색인의 UTF-8 바이트를 그대로 본다.
///
/// 결과가 NSRegularExpression(대소문자 무시)과 같아야 하므로 확실한 경우만 맡는다.
/// - 패턴: ASCII와 "아는 글자"(아래), 그리고 아래 문법만. 그 밖이면 만들지 않는다(nil) → 전부 NSRegularExpression으로.
///   글자, `.`, `\d \D \w \W \s \S`, `[...]`, `^ $`, `* + ? {n} {n,} {n,m}`(게으른 꼴 포함), `( )`, `(?: )`, `|`
/// - 글: 제어 문자나 모르는 글자를 만나기 전에 맞으면 맞음. 만나면 모름(nil) → 그 글만 NSRegularExpression으로.
/// - 아는 글자: ASCII, 그리고 한글 음절·호환 자모, 한자(기본 영역), 히라가나·가타카나.
///   이 글자들은 대소문자가 없고 모두 낱말 글자(\w)이며 숫자·공백이 아니라서 뜻이 분명하다.
///   악센트 붙은 라틴 글자 등은 대소문자 접기와 유니코드 분류가 얽히므로 맡지 않는다.
///
/// 맞는지 아닌지만 보므로 묶음의 내용이나 욕심·게으름 차이는 결과에 영향이 없다.
/// 상태를 한꺼번에 따라가는 방식(Thompson)이라 글 길이에 비례하는 시간만 쓴다.
public final class FastRegex {
    enum Op: UInt8 { case char, set, any, split, jump, begin, end, match }

    struct Instruction {
        var op: Op
        var char: UInt32 = 0
        /// set: ASCII 밖의 아는 글자에 대한 답. (전부 맞음 || ranges 안) != negated
        var wide: Bool = false
        var negated: Bool = false
        var rangeStart: Int32 = 0
        var rangeCount: Int32 = 0
        var x: Int32 = 0
        var y: Int32 = 0
        var low: UInt64 = 0
        var high: UInt64 = 0
    }

    static let maxProgram = 600
    let program: UnsafeMutablePointer<Instruction>
    let count: Int
    /// 묶음([가-힣] 등)의 ASCII 밖 범위들: (처음, 끝) 쌍을 이어 놓은 것
    let ranges: UnsafeMutablePointer<UInt32>
    /// 패턴이 ^로만 시작하면 첫 자리에서만 출발한다.
    let anchoredStart: Bool
    /// 정규식마다 다른 번호. 스레드별 상태 전이 표가 어느 정규식의 것인지 가린다(객체 주소는 재사용될 수 있어 쓰지 않는다).
    let serial: UInt64
    private static let serialLock = NSLock()
    nonisolated(unsafe) private static var lastSerial: UInt64 = 0
    /// 맞는 부분의 첫 글자가 될 수 있는 ASCII 글자들. 진행 중인 상태가 없을 때 여기에 없는 글자는 바로 건너뛴다.
    /// (긴 경로에서 `/` 같은 출발 글자가 나올 때까지 자리마다 상태를 풀어 보지 않아도 된다.)
    let firstLow: UInt64
    let firstHigh: UInt64
    /// 패턴이 글자 아닌 ASCII(문장부호·숫자)로 시작하면 그 머리글. 진행 중인 상태가 없을 때 이 글이 나오는 곳으로 바로 건너뛴다.
    /// 영문자는 넣지 않는다: 대소문자가 다르거나 ſ처럼 접히는 글자가 글에 있으면 바이트 비교로는 놓친다.
    /// 문장부호·숫자는 그 글자 자체로만 맞으므로, 건너뛴 구간에 모르는 글자가 있어도 거기서 맞기 시작할 수 없다.
    let prefix: UnsafeMutablePointer<UInt8>
    let prefixCount: Int
    /// 글의 처음도 끝도 아닌 자리에서, 명령마다 글자를 쓰지 않고 닿는 "글자를 쓰는 명령"들을 미리 구해 둔 표.
    /// closureStart[pc]..<closureStart[pc + 1] 이 closureItems 안의 구간이고, closureMatch[pc]는 match에 닿는지다.
    /// 자리마다 스택으로 풀어 보는 것보다 훨씬 싸다. 표가 너무 크면 만들지 않는다(nil).
    let closureStart: UnsafeMutablePointer<Int32>?
    let closureItems: UnsafeMutablePointer<UInt16>
    let closureMatch: UnsafeMutablePointer<Bool>

    deinit {
        program.deallocate()
        ranges.deallocate()
        prefix.deallocate()
        closureStart?.deallocate()
        closureItems.deallocate()
        closureMatch.deallocate()
    }

    /// ASCII 밖에서 뜻이 분명한 글자인가
    @inline(__always) static func isKnownWide(_ c: UInt32) -> Bool {
        (c >= 0xAC00 && c <= 0xD7A3) || (c >= 0x4E00 && c <= 0x9FA5) || (c >= 0x3131 && c <= 0x318E)
            || (c >= 0x3041 && c <= 0x3096) || (c >= 0x30A1 && c <= 0x30FA) || c == 0x30FC
    }

    private init(_ instructions: [Instruction], ranges table: [UInt32], anchoredStart: Bool) {
        ranges = .allocate(capacity: max(table.count, 1))
        ranges.initialize(from: table, count: table.count)
        count = instructions.count
        program = .allocate(capacity: instructions.count)
        program.initialize(from: instructions, count: instructions.count)
        self.anchoredStart = anchoredStart
        Self.serialLock.lock()
        Self.lastSerial += 1
        serial = Self.lastSerial
        Self.serialLock.unlock()
        // 처음 자리에서 글자를 쓰지 않고 닿을 수 있는 명령들을 모은다. ^는 지나갈 수 있다고 보고(넉넉하게), $는 막힌 것으로 본다.
        var low: UInt64 = 0, high: UInt64 = 0
        var seen = [Bool](repeating: false, count: instructions.count)
        var stack = [0]
        while let pc = stack.popLast() {
            if seen[pc] { continue }
            seen[pc] = true
            let ins = instructions[pc]
            switch ins.op {
            case .jump: stack.append(Int(ins.x))
            case .split: stack.append(Int(ins.x)); stack.append(Int(ins.y))
            case .begin: stack.append(pc + 1)
            case .end, .match: break
            case .char:
                if ins.char < 64 { low |= UInt64(1) << UInt64(ins.char) } else if ins.char < 128 { high |= UInt64(1) << UInt64(ins.char - 64) }
            case .set: low |= ins.low; high |= ins.high
            case .any: low = ~0; high = ~0
            }
        }
        firstLow = low
        firstHigh = high
        var head: [UInt8] = []
        if !anchoredStart {
            for ins in instructions {
                guard ins.op == .char, ins.char > 0x20, ins.char < 0x7F, !(ins.char >= 97 && ins.char <= 122) else { break }
                head.append(UInt8(ins.char))
            }
        }
        prefix = .allocate(capacity: max(head.count, 1))
        prefix.initialize(from: head, count: head.count)
        prefixCount = head.count

        var starts: [Int32] = [], items: [UInt16] = [], reaches: [Bool] = []
        var tooBig = false
        for origin in 0..<instructions.count {
            starts.append(Int32(items.count))
            var visited = [Bool](repeating: false, count: instructions.count)
            var pending = [origin]
            var reachesMatch = false
            while let pc = pending.popLast() {
                if visited[pc] { continue }
                visited[pc] = true
                let ins = instructions[pc]
                switch ins.op {
                case .jump: pending.append(Int(ins.x))
                case .split: pending.append(Int(ins.x)); pending.append(Int(ins.y))
                case .begin, .end: break // 처음도 끝도 아닌 자리에서는 지나갈 수 없다.
                case .match: reachesMatch = true
                case .char, .set, .any: items.append(UInt16(pc))
                }
            }
            reaches.append(reachesMatch)
            if items.count > 40_000 { tooBig = true; break }
        }
        starts.append(Int32(items.count))
        closureItems = .allocate(capacity: max(items.count, 1))
        closureItems.initialize(from: items, count: items.count)
        closureMatch = .allocate(capacity: max(reaches.count, 1))
        closureMatch.initialize(from: reaches, count: reaches.count)
        if tooBig {
            closureStart = nil
        } else {
            let table = UnsafeMutablePointer<Int32>.allocate(capacity: starts.count)
            table.initialize(from: starts, count: starts.count)
            closureStart = table
        }
    }

    public static func compile(_ pattern: String) -> FastRegex? {
        var parser = Parser(pattern.unicodeScalars.map(\.value))
        guard let node = parser.parse() else { return nil }
        var out: [Instruction] = []
        var table: [UInt32] = []
        guard emit(node, &out, &table) else { return nil }
        out.append(Instruction(op: .match))
        guard out.count <= maxProgram else { return nil }
        return FastRegex(out, ranges: table, anchoredStart: startsAnchored(node))
    }

    // MARK: - 문법 나무

    indirect enum Node {
        case char(UInt32)
        /// ASCII 비트맵 둘, ASCII 밖의 아는 글자가 전부 맞는지, ASCII 밖 범위들, 뒤집기([^...])
        case set(UInt64, UInt64, Bool, [UInt32], Bool)
        case any
        case begin
        case end
        case sequence([Node])
        case alternation([Node])
        case repetition(Node, Int, Int) // 최대 -1은 끝없음
    }

    private static func startsAnchored(_ node: Node) -> Bool {
        switch node {
        case .begin: return true
        case .sequence(let items): return items.first.map(startsAnchored) ?? false
        case .alternation(let items): return !items.isEmpty && items.allSatisfy(startsAnchored)
        default: return false
        }
    }

    private static func emit(_ node: Node, _ out: inout [Instruction], _ table: inout [UInt32]) -> Bool {
        guard out.count <= maxProgram else { return false }
        switch node {
        case .char(let c): out.append(Instruction(op: .char, char: c))
        case .set(let low, let high, let wide, let list, let negated):
            out.append(Instruction(op: .set, wide: wide, negated: negated, rangeStart: Int32(table.count / 2), rangeCount: Int32(list.count / 2),
                                   low: low, high: high))
            table.append(contentsOf: list)
        case .any: out.append(Instruction(op: .any))
        case .begin: out.append(Instruction(op: .begin))
        case .end: out.append(Instruction(op: .end))
        case .sequence(let items):
            for item in items { guard emit(item, &out, &table) else { return false } }
        case .alternation(let items):
            var jumps: [Int] = []
            for (i, item) in items.enumerated() {
                if i < items.count - 1 {
                    let split = out.count
                    out.append(Instruction(op: .split))
                    out[split].x = Int32(out.count)
                    guard emit(item, &out, &table) else { return false }
                    jumps.append(out.count)
                    out.append(Instruction(op: .jump))
                    out[split].y = Int32(out.count)
                } else {
                    guard emit(item, &out, &table) else { return false }
                }
            }
            for j in jumps { out[j].x = Int32(out.count) }
        case .repetition(let inner, let low, let high):
            for _ in 0..<low { guard emit(inner, &out, &table) else { return false } }
            if high < 0 {
                let split = out.count
                out.append(Instruction(op: .split))
                out[split].x = Int32(out.count)
                guard emit(inner, &out, &table) else { return false }
                out.append(Instruction(op: .jump, x: Int32(split)))
                out[split].y = Int32(out.count)
            } else {
                var splits: [Int] = []
                for _ in 0..<(high - low) {
                    splits.append(out.count)
                    out.append(Instruction(op: .split))
                    out[out.count - 1].x = Int32(out.count)
                    guard emit(inner, &out, &table) else { return false }
                }
                for s in splits { out[s].y = Int32(out.count) }
            }
        }
        return out.count <= maxProgram
    }

    // MARK: - 해석

    private struct Parser {
        let p: [UInt32]
        var i = 0
        var depth = 0

        init(_ pattern: [UInt32]) { p = pattern }

        mutating func parse() -> Node? {
            guard !p.isEmpty, p.allSatisfy({ ($0 >= 0x20 && $0 < 0x7F) || FastRegex.isKnownWide($0) }) else { return nil }
            guard let node = alternation(), i == p.count else { return nil }
            return node
        }

        private mutating func alternation() -> Node? {
            var branches: [Node] = []
            while true {
                guard let s = sequence() else { return nil }
                branches.append(s)
                if i < p.count && p[i] == UInt32(UInt8(ascii: "|")) { i += 1 } else { break }
            }
            return branches.count == 1 ? branches[0] : .alternation(branches)
        }

        private mutating func sequence() -> Node? {
            var items: [Node] = []
            while i < p.count {
                let c = p[i]
                if c == UInt32(UInt8(ascii: "|")) { break }
                if c == UInt32(UInt8(ascii: ")")) {
                    if depth == 0 { return nil }
                    break
                }
                guard let atom = atom() else { return nil }
                var isAnchor = false
                switch atom {
                case .begin, .end: isAnchor = true
                default: break
                }
                guard let quantified = quantifier(atom, allowed: !isAnchor) else { return nil }
                items.append(quantified)
            }
            return .sequence(items)
        }

        private mutating func atom() -> Node? {
            let c = p[i]
            i += 1
            switch c {
            case UInt32(UInt8(ascii: "(")):
                if i < p.count && p[i] == UInt32(UInt8(ascii: "?")) {
                    // (?: ) 만 안다. 앞뒤 살피기·옵션·이름 붙은 묶음은 맡지 않는다.
                    guard i + 1 < p.count, p[i + 1] == UInt32(UInt8(ascii: ":")) else { return nil }
                    i += 2
                }
                depth += 1
                guard let inner = alternation(), i < p.count, p[i] == UInt32(UInt8(ascii: ")")) else { return nil }
                i += 1
                depth -= 1
                return inner
            case UInt32(UInt8(ascii: "[")): return characterClass()
            case UInt32(UInt8(ascii: ".")): return .any
            case UInt32(UInt8(ascii: "^")): return .begin
            case UInt32(UInt8(ascii: "$")): return .end
            case UInt32(UInt8(ascii: "\\")):
                guard i < p.count else { return nil }
                let e = p[i]
                i += 1
                if let (low, high, wide) = Self.shorthand(e) { return .set(low, high, wide, [], false) }
                guard Self.isPunctuation(e) else { return nil }
                return .char(e)
            case UInt32(UInt8(ascii: "*")), UInt32(UInt8(ascii: "+")), UInt32(UInt8(ascii: "?")), UInt32(UInt8(ascii: "{")), UInt32(UInt8(ascii: "}")), UInt32(UInt8(ascii: "]")):
                return nil
            default:
                return .char(c >= 65 && c <= 90 ? c + 32 : c)
            }
        }

        private mutating func quantifier(_ atom: Node, allowed: Bool) -> Node? {
            guard i < p.count else { return atom }
            var low = 1, high = 1
            switch p[i] {
            case UInt32(UInt8(ascii: "*")): low = 0; high = -1; i += 1
            case UInt32(UInt8(ascii: "+")): low = 1; high = -1; i += 1
            case UInt32(UInt8(ascii: "?")): low = 0; high = 1; i += 1
            case UInt32(UInt8(ascii: "{")):
                i += 1
                guard let a = number() else { return nil }
                low = a; high = a
                if i < p.count && p[i] == UInt32(UInt8(ascii: ",")) {
                    i += 1
                    if i < p.count && p[i] == UInt32(UInt8(ascii: "}")) { high = -1 } else {
                        guard let b = number(), b >= a else { return nil }
                        high = b
                    }
                }
                guard i < p.count, p[i] == UInt32(UInt8(ascii: "}")) else { return nil }
                i += 1
            default:
                return atom
            }
            guard allowed, low <= 64, high <= 64 else { return nil }
            if i < p.count {
                // 게으른 꼴(*? 등)은 맞는지 여부가 같다. 독점 꼴(*+ 등)과 겹친 수량자는 맡지 않는다.
                if p[i] == UInt32(UInt8(ascii: "?")) { i += 1 }
                if i < p.count, [UInt32(UInt8(ascii: "*")), UInt32(UInt8(ascii: "+")), UInt32(UInt8(ascii: "?")), UInt32(UInt8(ascii: "{"))].contains(p[i]) { return nil }
            }
            return .repetition(atom, low, high)
        }

        private mutating func number() -> Int? {
            var value = 0, digits = 0
            while i < p.count, p[i] >= 48, p[i] <= 57, digits < 4 {
                value = value * 10 + Int(p[i] - 48)
                i += 1
                digits += 1
            }
            return digits > 0 ? value : nil
        }

        private mutating func characterClass() -> Node? {
            var low: UInt64 = 0, high: UInt64 = 0
            var wide = false
            var list: [UInt32] = []
            func add(_ b: UInt32) {
                if b < 64 { low |= UInt64(1) << UInt64(b) } else { high |= UInt64(1) << UInt64(b - 64) }
            }
            var negated = false
            if i < p.count && p[i] == UInt32(UInt8(ascii: "^")) { negated = true; i += 1 }
            var any = false
            while true {
                guard i < p.count else { return nil }
                var c = p[i]
                if c == UInt32(UInt8(ascii: "]")) { break }
                i += 1
                var single = true
                if c == UInt32(UInt8(ascii: "\\")) {
                    guard i < p.count else { return nil }
                    let e = p[i]
                    i += 1
                    if let (l, h, w) = Self.shorthand(e) {
                        low |= l; high |= h
                        if w { wide = true }
                        single = false
                    } else {
                        guard Self.isPunctuation(e) else { return nil }
                        c = e
                    }
                } else if !Self.isClassPlain(c) {
                    return nil
                }
                any = true
                guard single else {
                    // \d-x 같은 꼴은 맡지 않는다.
                    if i < p.count && p[i] == UInt32(UInt8(ascii: "-")) { return nil }
                    continue
                }
                if i + 1 < p.count && p[i] == UInt32(UInt8(ascii: "-")) && p[i + 1] != UInt32(UInt8(ascii: "]")) {
                    i += 1
                    var d = p[i]
                    i += 1
                    if d == UInt32(UInt8(ascii: "\\")) {
                        guard i < p.count, Self.isPunctuation(p[i]) else { return nil }
                        d = p[i]
                        i += 1
                    } else if !Self.isClassPlain(d) {
                        return nil
                    }
                    // 범위의 두 끝은 둘 다 ASCII이거나 둘 다 아는 글자여야 한다. 섞이면 그 사이의 글자들이
                    // 대소문자 접기로 ASCII 글자까지 끌어들일 수 있다(예: K 기호와 k).
                    guard d >= c, (c < 128) == (d < 128) else { return nil }
                    if c < 128 { for b in c...d { add(b) } } else { list.append(c); list.append(d) }
                } else {
                    if i < p.count && p[i] == UInt32(UInt8(ascii: "-")) { return nil } // 끝에 놓인 -
                    if c < 128 { add(c) } else { list.append(c); list.append(c) }
                }
            }
            i += 1
            guard any else { return nil }
            // 대소문자 무시: 한쪽이 있으면 다른 쪽도 넣는다.
            let lower = (high >> 33) & 0x3FF_FFFF, upper = (high >> 1) & 0x3FF_FFFF
            high |= (lower << 1) | (upper << 33)
            if negated { low = ~low; high = ~high }
            return .set(low, high, wide, list, negated)
        }

        /// 묶음 안에서 \ 없이 써도 뜻이 분명한 글자
        private static func isClassPlain(_ c: UInt32) -> Bool {
            (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || FastRegex.isKnownWide(c)
                || c < 128 && Self.classPunctuation.contains(UInt8(c))
        }

        /// 묶음 안에서 특별한 뜻이 없는 문장부호. `[ ] \ ^ - & { } $ :` 는 뜻이 있을 수 있어 \ 를 붙였을 때만 받는다.
        private static let classPunctuation: Set<UInt8> = Set("_ .,/!#%'()*+;<=>?@~|\"".utf8)

        /// \ 뒤에 와서 그 글자 자체를 뜻하는 것(영문자·숫자는 뜻이 따로 있으므로 뺀다)
        private static func isPunctuation(_ c: UInt32) -> Bool {
            c > 0x20 && c < 0x7F && !((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122))
        }

        /// 셋째 값: ASCII 밖의 아는 글자(모두 낱말 글자, 숫자·공백 아님)가 여기에 드는가
        private static func shorthand(_ e: UInt32) -> (UInt64, UInt64, Bool)? {
            let digits: UInt64 = 0x03FF_0000_0000_0000
            let letters: UInt64 = 0x07FF_FFFE_07FF_FFFE
            let underscore: UInt64 = UInt64(1) << 31
            let spaces: UInt64 = (UInt64(1) << 9) | (UInt64(1) << 10) | (UInt64(1) << 12) | (UInt64(1) << 13) | (UInt64(1) << 32)
            switch e {
            case UInt32(UInt8(ascii: "d")): return (digits, 0, false)
            case UInt32(UInt8(ascii: "D")): return (~digits, ~0, true)
            case UInt32(UInt8(ascii: "w")): return (digits, letters | underscore, true)
            case UInt32(UInt8(ascii: "W")): return (~digits, ~(letters | underscore), false)
            case UInt32(UInt8(ascii: "s")): return (spaces, 0, false)
            case UInt32(UInt8(ascii: "S")): return (~spaces, ~0, true)
            default: return nil
            }
        }
    }

    // MARK: - 실행

    /// 스레드마다 하나씩 두는 작업 공간
    public struct Scratch {
        let current: UnsafeMutablePointer<UInt16>
        let next: UnsafeMutablePointer<UInt16>
        let stack: UnsafeMutablePointer<UInt16>
        let mark: UnsafeMutablePointer<UInt32>
        var generation: UInt32 = 0
        /// 지금 쓰는 정규식의 상태 전이 표(처음 쓸 때 만든다)
        var automaton: Automaton?

        public init() {
            current = .allocate(capacity: FastRegex.maxProgram + 1)
            next = .allocate(capacity: FastRegex.maxProgram + 1)
            stack = .allocate(capacity: FastRegex.maxProgram * 2 + 2)
            mark = .allocate(capacity: FastRegex.maxProgram + 1)
            mark.initialize(repeating: 0, count: FastRegex.maxProgram + 1)
        }

        public func free() {
            current.deallocate()
            next.deallocate()
            stack.deallocate()
            mark.deallocate()
        }
    }

    /// pc에서 글자를 쓰지 않고 갈 수 있는 곳을 모두 list에 넣는다. match에 닿으면 true.
    @inline(__always)
    private func add(_ start: Int, _ list: UnsafeMutablePointer<UInt16>, _ n: inout Int, atStart: Bool, atEnd: Bool, _ s: inout Scratch) -> Bool {
        var top = 0
        s.stack[0] = UInt16(start)
        top = 1
        while top > 0 {
            top -= 1
            let pc = Int(s.stack[top])
            if s.mark[pc] == s.generation { continue }
            s.mark[pc] = s.generation
            let ins = program[pc]
            switch ins.op {
            case .jump:
                s.stack[top] = UInt16(ins.x); top += 1
            case .split:
                s.stack[top] = UInt16(ins.y); top += 1
                s.stack[top] = UInt16(ins.x); top += 1
            case .begin:
                if atStart { s.stack[top] = UInt16(pc + 1); top += 1 }
            case .end:
                if atEnd { s.stack[top] = UInt16(pc + 1); top += 1 }
            case .match:
                return true
            default:
                list[n] = UInt16(pc)
                n += 1
            }
        }
        return false
    }

    /// 한 번 본 "상태 묶음 + 글자 → 다음 상태 묶음"을 기억해 두는 표(지연 DFA). 스레드마다, 정규식마다 하나.
    /// 상태는 "이 자리에 막 도착한 명령들"의 묶음이다. ASCII 글자만 표로 처리하고, 그 밖의 글자를 만나면
    /// 그 자리부터 simulate가 이어받는다. 상태가 너무 많아지면 표를 더 늘리지 않고 simulate로 넘긴다.
    final class Automaton {
        static let maxStates = 128
        static let matchesHere: UInt8 = 1, matchesAtEnd: UInt8 = 2, idle: UInt8 = 4
        let owner: UInt64
        /// [상태 * 128 + 글자] → 다음 상태, 아직 모르면 -1
        let transitions: UnsafeMutablePointer<Int32>
        let flags: UnsafeMutablePointer<UInt8>
        /// 상태마다: 도착한 명령들(정렬), 그리고 거기서 글자를 쓰지 않고 닿는 "글자를 쓰는 명령"들
        var arrived: [[UInt16]] = []
        var consuming: [[UInt16]] = []
        var index: [[UInt16]: Int32] = [:]
        var full = false

        init(owner: UInt64) {
            self.owner = owner
            transitions = .allocate(capacity: Self.maxStates * 128)
            transitions.initialize(repeating: -1, count: Self.maxStates * 128)
            flags = .allocate(capacity: Self.maxStates)
            flags.initialize(repeating: 0, count: Self.maxStates)
        }

        deinit {
            transitions.deallocate()
            flags.deallocate()
        }
    }

    @inline(__always) private func bump(_ s: inout Scratch) {
        s.generation &+= 1
        if s.generation == 0 {
            s.mark.update(repeating: 0, count: FastRegex.maxProgram + 1)
            s.generation = 1
        }
    }

    /// 도착한 명령 묶음으로 상태를 찾거나 새로 만든다. 꽉 찼으면 -1.
    private func state(for arrived: [UInt16], initial: Bool, _ a: Automaton, _ s: inout Scratch) -> Int32 {
        if !initial, let known = a.index[arrived] { return known }
        guard a.arrived.count < Automaton.maxStates, let closureStart else {
            a.full = true
            return -1
        }
        var flags: UInt8 = 0
        var consuming: [UInt16] = []
        if initial {
            // 글의 맨 처음: ^를 지나갈 수 있다.
            bump(&s)
            var n = 0
            if add(0, s.next, &n, atStart: true, atEnd: false, &s) { flags |= Automaton.matchesHere }
            consuming = (0..<n).map { s.next[$0] }
        } else {
            // 고정되지 않은 패턴은 어느 자리에서나 처음(0)에서도 출발한다.
            let origins = anchoredStart ? arrived : arrived + [0]
            var seen = Set<UInt16>()
            for pc in origins {
                if closureMatch[Int(pc)] { flags |= Automaton.matchesHere }
                for j in Int(closureStart[Int(pc)])..<Int(closureStart[Int(pc) + 1]) where seen.insert(closureItems[j]).inserted {
                    consuming.append(closureItems[j])
                }
            }
            // 글의 끝: $를 지나갈 수 있다.
            bump(&s)
            var n = 0
            for pc in origins where add(Int(pc), s.next, &n, atStart: false, atEnd: true, &s) {
                flags |= Automaton.matchesAtEnd
                break
            }
            if arrived.isEmpty { flags |= Automaton.idle }
        }
        let id = Int32(a.arrived.count)
        a.arrived.append(arrived)
        a.consuming.append(consuming)
        a.flags[Int(id)] = flags
        if !initial { a.index[arrived] = id }
        return id
    }

    /// 상태에서 글자 c(ASCII, 소문자로 접은 것)를 읽은 다음 상태. 꽉 찼으면 -1.
    private func transition(_ from: Int, _ c: UInt32, _ a: Automaton, _ s: inout Scratch) -> Int32 {
        var arrived: [UInt16] = []
        for pc in a.consuming[from] {
            let ins = program[Int(pc)]
            let ok: Bool
            switch ins.op {
            case .char: ok = ins.char == c
            case .set: ok = (c < 64 ? ins.low >> UInt64(c) : ins.high >> UInt64(c - 64)) & 1 != 0
            default: ok = true
            }
            if ok { arrived.append(pc + 1) }
        }
        arrived.sort()
        let to = state(for: arrived, initial: false, a, &s)
        if to >= 0 { a.transitions[from << 7 | Int(c)] = to }
        return to
    }

    /// 맞으면 true, 안 맞으면 false. 이 매처가 판단할 수 없는 글자(제어 문자·모르는 글자)를 만나면 nil.
    @inline(__always)
    public func matches(_ text: UnsafePointer<UInt8>, _ length: Int, _ s: inout Scratch) -> Bool? {
        guard length > 0, closureStart != nil else { return simulate(text, length, &s, from: 0, count: 0) }
        if s.automaton?.owner != serial {
            let fresh = Automaton(owner: serial)
            _ = state(for: [], initial: true, fresh, &s)
            s.automaton = fresh
        }
        guard let a = s.automaton, !a.full else { return simulate(text, length, &s, from: 0, count: 0) }
        let transitions = a.transitions, flags = a.flags
        var state = 0
        var position = 0
        while position < length {
            let f = flags[state]
            if f & Automaton.matchesHere != 0 { return true }
            if f & Automaton.idle != 0 {
                if anchoredStart { return false }
                if prefixCount > 0 {
                    // 진행 중인 상태가 없으면 머리글이 나오는 곳으로 바로 간다. 없으면 맞을 수 없다.
                    let rest = length - position
                    let found = prefixCount == 1 ? memchr(text + position, Int32(prefix[0]), rest) : memmem(text + position, rest, prefix, prefixCount)
                    guard let found else { return false }
                    position = UnsafePointer(found.assumingMemoryBound(to: UInt8.self)) - text
                }
            }
            let raw = text[position]
            var to: Int32 = -1
            if raw >= 0x20 && raw < 0x7F {
                let c = Int(raw >= 65 && raw <= 90 ? raw + 32 : raw)
                to = transitions[state << 7 | c]
                if to < 0 { to = transition(state, UInt32(c), a, &s) }
            }
            if to < 0 {
                // 표로 다루지 않는 글자이거나 표가 꽉 찼다: 이 자리부터 하나씩 따라간다.
                let arrived = a.arrived[state]
                for (k, pc) in arrived.enumerated() { s.current[k] = pc }
                return simulate(text, length, &s, from: position, count: arrived.count)
            }
            state = Int(to)
            position += 1
        }
        return flags[state] & Automaton.matchesAtEnd != 0
    }

    /// 상태 묶음을 글자마다 직접 따라간다. position 자리에 막 도착한 명령들이 s.current에 count개 들어 있다.
    private func simulate(_ text: UnsafePointer<UInt8>, _ length: Int, _ s: inout Scratch, from start: Int, count: Int) -> Bool? {
        let current = s.current, next = s.next
        var currentCount = count
        var position = start
        while true {
            s.generation &+= 1
            if s.generation == 0 {
                s.mark.update(repeating: 0, count: FastRegex.maxProgram + 1)
                s.generation = 1
            }
            if currentCount == 0 && position > 0 && prefixCount > 0 {
                // 진행 중인 상태가 없으면 머리글이 나오는 곳으로 바로 간다. 없으면 맞을 수 없다.
                let rest = length - position
                let found = prefixCount == 1 ? memchr(text + position, Int32(prefix[0]), rest) : memmem(text + position, rest, prefix, prefixCount)
                guard let found else { return false }
                position = UnsafePointer(found.assumingMemoryBound(to: UInt8.self)) - text
            } else if currentCount == 0 && position > 0 {
                // 진행 중인 상태가 없으면 출발 글자가 나올 때까지 건너뛴다. ASCII 밖 글자와 제어 문자는 아래에서 제대로 본다.
                while position < length {
                    let b = text[position]
                    if b < 0x20 || b >= 0x7F { break }
                    let f = UInt64(b >= 65 && b <= 90 ? b + 32 : b)
                    if (f < 64 ? firstLow >> f : firstHigh >> (f - 64)) & 1 != 0 { break }
                    position += 1
                }
            }
            // 앞 단계에서 넘어온 상태를 이 자리 기준으로 풀어 넣는다.
            var nextCount = 0
            let atEnd = position == length
            if let closureStart, position > 0, !atEnd {
                // 가운데 자리: 미리 구해 둔 표에서 옮겨 담기만 한다.
                let generation = s.generation
                let mark = s.mark
                var k = 0
                let extra = anchoredStart ? 0 : 1 // 고정되지 않은 패턴은 자리마다 처음(0)에서도 출발한다.
                while k < currentCount + extra {
                    let pc = k < currentCount ? Int(current[k]) : 0
                    if closureMatch[pc] { return true }
                    var j = Int(closureStart[pc])
                    let stop = Int(closureStart[pc + 1])
                    while j < stop {
                        let q = closureItems[j]
                        if mark[Int(q)] != generation {
                            mark[Int(q)] = generation
                            next[nextCount] = q
                            nextCount += 1
                        }
                        j += 1
                    }
                    k += 1
                }
            } else {
                for k in 0..<currentCount {
                    if add(Int(current[k]), next, &nextCount, atStart: position == 0, atEnd: atEnd, &s) { return true }
                }
                if position == 0 || !anchoredStart {
                    if add(0, next, &nextCount, atStart: position == 0, atEnd: atEnd, &s) { return true }
                }
            }
            if atEnd { return false }
            if nextCount == 0 && anchoredStart { return false }
            let raw = text[position]
            var c = UInt32(raw)
            var width = 1
            if raw >= 0x80 {
                // 아는 글자는 모두 3바이트짜리다.
                guard raw & 0xF0 == 0xE0, position + 2 < length,
                      text[position + 1] & 0xC0 == 0x80, text[position + 2] & 0xC0 == 0x80 else { return nil }
                c = UInt32(raw & 0x0F) << 12 | UInt32(text[position + 1] & 0x3F) << 6 | UInt32(text[position + 2] & 0x3F)
                guard FastRegex.isKnownWide(c) else { return nil }
                width = 3
            } else if raw < 0x20 || raw == 0x7F {
                return nil
            } else if raw >= 65 && raw <= 90 {
                c += 32
            }
            // 글자 하나를 쓰고 넘어갈 상태만 남긴다.
            currentCount = 0
            for k in 0..<nextCount {
                let pc = Int(next[k])
                let ins = program[pc]
                let ok: Bool
                switch ins.op {
                case .char: ok = ins.char == c
                case .set:
                    if c < 128 {
                        ok = (c < 64 ? ins.low >> UInt64(c) : ins.high >> UInt64(c - 64)) & 1 != 0
                    } else {
                        var inside = ins.wide
                        if !inside {
                            var r = Int(ins.rangeStart) * 2
                            let stop = r + Int(ins.rangeCount) * 2
                            while r < stop {
                                if c >= ranges[r] && c <= ranges[r + 1] { inside = true; break }
                                r += 2
                            }
                        }
                        ok = inside != ins.negated
                    }
                default: ok = true // any
                }
                if ok { current[currentCount] = UInt16(pc + 1); currentCount += 1 }
            }
            position += width
        }
    }
}
