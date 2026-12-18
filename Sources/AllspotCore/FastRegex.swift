import Foundation

/// 자주 쓰는 정규식 문법만 아는 가벼운 매처. 이름 수백만 개에 NSRegularExpression을 돌리면
/// 이름마다 문자열 객체를 만들어야 해서 느리다. 여기서는 색인의 UTF-8 바이트를 그대로 본다.
///
/// 결과가 NSRegularExpression(대소문자 무시)과 같아야 하므로 확실한 경우만 맡는다.
/// - 패턴: ASCII만, 그리고 아래 문법만. 그 밖이면 만들지 않는다(nil) → 전부 NSRegularExpression으로.
///   글자, `.`, `\d \D \w \W \s \S`, `[...]`, `^ $`, `* + ? {n} {n,} {n,m}`(게으른 꼴 포함), `( )`, `(?: )`, `|`
/// - 글: 제어 문자나 ASCII 밖 글자를 만나기 전에 맞으면 맞음. 만나면 모름(nil) → 그 글만 NSRegularExpression으로.
///
/// 맞는지 아닌지만 보므로 묶음의 내용이나 욕심·게으름 차이는 결과에 영향이 없다.
/// 상태를 한꺼번에 따라가는 방식(Thompson)이라 글 길이에 비례하는 시간만 쓴다.
public final class FastRegex {
    enum Op: UInt8 { case byte, set, any, split, jump, begin, end, match }

    struct Instruction {
        var op: Op
        var byte: UInt8 = 0
        var x: Int32 = 0
        var y: Int32 = 0
        var low: UInt64 = 0
        var high: UInt64 = 0
    }

    static let maxProgram = 600
    let program: UnsafeMutablePointer<Instruction>
    let count: Int
    /// 패턴이 ^로만 시작하면 첫 자리에서만 출발한다.
    let anchoredStart: Bool

    deinit { program.deallocate() }

    private init(_ instructions: [Instruction], anchoredStart: Bool) {
        count = instructions.count
        program = .allocate(capacity: instructions.count)
        program.initialize(from: instructions, count: instructions.count)
        self.anchoredStart = anchoredStart
    }

    public static func compile(_ pattern: String) -> FastRegex? {
        var parser = Parser(Array(pattern.utf8))
        guard let node = parser.parse() else { return nil }
        var out: [Instruction] = []
        guard emit(node, &out) else { return nil }
        out.append(Instruction(op: .match))
        guard out.count <= maxProgram else { return nil }
        return FastRegex(out, anchoredStart: startsAnchored(node))
    }

    // MARK: - 문법 나무

    indirect enum Node {
        case byte(UInt8)
        case set(UInt64, UInt64)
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

    private static func emit(_ node: Node, _ out: inout [Instruction]) -> Bool {
        guard out.count <= maxProgram else { return false }
        switch node {
        case .byte(let b): out.append(Instruction(op: .byte, byte: b))
        case .set(let low, let high): out.append(Instruction(op: .set, low: low, high: high))
        case .any: out.append(Instruction(op: .any))
        case .begin: out.append(Instruction(op: .begin))
        case .end: out.append(Instruction(op: .end))
        case .sequence(let items):
            for item in items { guard emit(item, &out) else { return false } }
        case .alternation(let items):
            var jumps: [Int] = []
            for (i, item) in items.enumerated() {
                if i < items.count - 1 {
                    let split = out.count
                    out.append(Instruction(op: .split))
                    out[split].x = Int32(out.count)
                    guard emit(item, &out) else { return false }
                    jumps.append(out.count)
                    out.append(Instruction(op: .jump))
                    out[split].y = Int32(out.count)
                } else {
                    guard emit(item, &out) else { return false }
                }
            }
            for j in jumps { out[j].x = Int32(out.count) }
        case .repetition(let inner, let low, let high):
            for _ in 0..<low { guard emit(inner, &out) else { return false } }
            if high < 0 {
                let split = out.count
                out.append(Instruction(op: .split))
                out[split].x = Int32(out.count)
                guard emit(inner, &out) else { return false }
                out.append(Instruction(op: .jump, x: Int32(split)))
                out[split].y = Int32(out.count)
            } else {
                var splits: [Int] = []
                for _ in 0..<(high - low) {
                    splits.append(out.count)
                    out.append(Instruction(op: .split))
                    out[out.count - 1].x = Int32(out.count)
                    guard emit(inner, &out) else { return false }
                }
                for s in splits { out[s].y = Int32(out.count) }
            }
        }
        return out.count <= maxProgram
    }

    // MARK: - 해석

    private struct Parser {
        let p: [UInt8]
        var i = 0
        var depth = 0

        init(_ pattern: [UInt8]) { p = pattern }

        mutating func parse() -> Node? {
            guard !p.isEmpty, p.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
            guard let node = alternation(), i == p.count else { return nil }
            return node
        }

        private mutating func alternation() -> Node? {
            var branches: [Node] = []
            while true {
                guard let s = sequence() else { return nil }
                branches.append(s)
                if i < p.count && p[i] == UInt8(ascii: "|") { i += 1 } else { break }
            }
            return branches.count == 1 ? branches[0] : .alternation(branches)
        }

        private mutating func sequence() -> Node? {
            var items: [Node] = []
            while i < p.count {
                let c = p[i]
                if c == UInt8(ascii: "|") { break }
                if c == UInt8(ascii: ")") {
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
            case UInt8(ascii: "("):
                if i < p.count && p[i] == UInt8(ascii: "?") {
                    // (?: ) 만 안다. 앞뒤 살피기·옵션·이름 붙은 묶음은 맡지 않는다.
                    guard i + 1 < p.count, p[i + 1] == UInt8(ascii: ":") else { return nil }
                    i += 2
                }
                depth += 1
                guard let inner = alternation(), i < p.count, p[i] == UInt8(ascii: ")") else { return nil }
                i += 1
                depth -= 1
                return inner
            case UInt8(ascii: "["): return characterClass()
            case UInt8(ascii: "."): return .any
            case UInt8(ascii: "^"): return .begin
            case UInt8(ascii: "$"): return .end
            case UInt8(ascii: "\\"):
                guard i < p.count else { return nil }
                let e = p[i]
                i += 1
                if let (low, high) = Self.shorthand(e) { return .set(low, high) }
                guard Self.isPunctuation(e) else { return nil }
                return .byte(e)
            case UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "?"), UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: "]"):
                return nil
            default:
                return .byte(c >= 65 && c <= 90 ? c + 32 : c)
            }
        }

        private mutating func quantifier(_ atom: Node, allowed: Bool) -> Node? {
            guard i < p.count else { return atom }
            var low = 1, high = 1
            switch p[i] {
            case UInt8(ascii: "*"): low = 0; high = -1; i += 1
            case UInt8(ascii: "+"): low = 1; high = -1; i += 1
            case UInt8(ascii: "?"): low = 0; high = 1; i += 1
            case UInt8(ascii: "{"):
                i += 1
                guard let a = number() else { return nil }
                low = a; high = a
                if i < p.count && p[i] == UInt8(ascii: ",") {
                    i += 1
                    if i < p.count && p[i] == UInt8(ascii: "}") { high = -1 } else {
                        guard let b = number(), b >= a else { return nil }
                        high = b
                    }
                }
                guard i < p.count, p[i] == UInt8(ascii: "}") else { return nil }
                i += 1
            default:
                return atom
            }
            guard allowed, low <= 64, high <= 64 else { return nil }
            if i < p.count {
                // 게으른 꼴(*? 등)은 맞는지 여부가 같다. 독점 꼴(*+ 등)과 겹친 수량자는 맡지 않는다.
                if p[i] == UInt8(ascii: "?") { i += 1 }
                if i < p.count, [UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "?"), UInt8(ascii: "{")].contains(p[i]) { return nil }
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
            func add(_ b: UInt8) {
                if b < 64 { low |= UInt64(1) << UInt64(b) } else { high |= UInt64(1) << UInt64(b - 64) }
            }
            var negated = false
            if i < p.count && p[i] == UInt8(ascii: "^") { negated = true; i += 1 }
            var any = false
            while true {
                guard i < p.count else { return nil }
                var c = p[i]
                if c == UInt8(ascii: "]") { break }
                i += 1
                var single = true
                if c == UInt8(ascii: "\\") {
                    guard i < p.count else { return nil }
                    let e = p[i]
                    i += 1
                    if let (l, h) = Self.shorthand(e) {
                        low |= l; high |= h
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
                    if i < p.count && p[i] == UInt8(ascii: "-") { return nil }
                    continue
                }
                if i + 1 < p.count && p[i] == UInt8(ascii: "-") && p[i + 1] != UInt8(ascii: "]") {
                    i += 1
                    var d = p[i]
                    i += 1
                    if d == UInt8(ascii: "\\") {
                        guard i < p.count, Self.isPunctuation(p[i]) else { return nil }
                        d = p[i]
                        i += 1
                    } else if !Self.isClassPlain(d) {
                        return nil
                    }
                    guard d >= c else { return nil }
                    for b in c...d { add(b) }
                } else {
                    if i < p.count && p[i] == UInt8(ascii: "-") { return nil } // 끝에 놓인 -
                    add(c)
                }
            }
            i += 1
            guard any else { return nil }
            // 대소문자 무시: 한쪽이 있으면 다른 쪽도 넣는다.
            let lower = (high >> 33) & 0x3FF_FFFF, upper = (high >> 1) & 0x3FF_FFFF
            high |= (lower << 1) | (upper << 33)
            if negated { low = ~low; high = ~high }
            return .set(low, high)
        }

        /// 묶음 안에서 \ 없이 써도 뜻이 분명한 글자
        private static func isClassPlain(_ c: UInt8) -> Bool {
            (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
                || c == UInt8(ascii: "_") || c == UInt8(ascii: " ") || c == UInt8(ascii: ".") || c == UInt8(ascii: ",")
        }

        /// \ 뒤에 와서 그 글자 자체를 뜻하는 것(영문자·숫자는 뜻이 따로 있으므로 뺀다)
        private static func isPunctuation(_ c: UInt8) -> Bool {
            c > 0x20 && c < 0x7F && !((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122))
        }

        private static func shorthand(_ e: UInt8) -> (UInt64, UInt64)? {
            let digits: UInt64 = 0x03FF_0000_0000_0000
            let letters: UInt64 = 0x07FF_FFFE_07FF_FFFE
            let underscore: UInt64 = UInt64(1) << 31
            let spaces: UInt64 = (UInt64(1) << 9) | (UInt64(1) << 10) | (UInt64(1) << 12) | (UInt64(1) << 13) | (UInt64(1) << 32)
            switch e {
            case UInt8(ascii: "d"): return (digits, 0)
            case UInt8(ascii: "D"): return (~digits, ~0)
            case UInt8(ascii: "w"): return (digits, letters | underscore)
            case UInt8(ascii: "W"): return (~digits, ~(letters | underscore))
            case UInt8(ascii: "s"): return (spaces, 0)
            case UInt8(ascii: "S"): return (~spaces, ~0)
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

    /// 맞으면 true, 안 맞으면 false. 이 매처가 판단할 수 없는 글자(제어 문자·ASCII 밖)를 만나면 nil.
    @inline(__always)
    public func matches(_ text: UnsafePointer<UInt8>, _ length: Int, _ s: inout Scratch) -> Bool? {
        let current = s.current, next = s.next
        var currentCount = 0
        var position = 0
        while true {
            s.generation &+= 1
            if s.generation == 0 {
                s.mark.update(repeating: 0, count: FastRegex.maxProgram + 1)
                s.generation = 1
            }
            // 앞 단계에서 넘어온 상태를 이 자리 기준으로 풀어 넣는다.
            var nextCount = 0
            let atEnd = position == length
            for k in 0..<currentCount {
                if add(Int(current[k]), next, &nextCount, atStart: position == 0, atEnd: atEnd, &s) { return true }
            }
            if position == 0 || !anchoredStart {
                if add(0, next, &nextCount, atStart: position == 0, atEnd: atEnd, &s) { return true }
            }
            if atEnd { return false }
            if nextCount == 0 && anchoredStart { return false }
            let raw = text[position]
            if raw < 0x20 || raw >= 0x7F { return nil }
            let byte = raw >= 65 && raw <= 90 ? raw + 32 : raw
            // 글자 하나를 쓰고 넘어갈 상태만 남긴다.
            currentCount = 0
            for k in 0..<nextCount {
                let pc = Int(next[k])
                let ins = program[pc]
                let ok: Bool
                switch ins.op {
                case .byte: ok = ins.byte == byte
                case .set: ok = (byte < 64 ? ins.low >> UInt64(byte) : ins.high >> UInt64(byte - 64)) & 1 != 0
                default: ok = true // any
                }
                if ok { current[currentCount] = UInt16(pc + 1); currentCount += 1 }
            }
            position += 1
        }
    }
}
