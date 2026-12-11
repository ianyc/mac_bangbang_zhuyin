import Foundation

/// 組字區裡的一格：一個注音音節，或是一個直接輸入的字元（英文字母、標點）。
public enum Token: Equatable {
    case syllable(Syllable)
    case literal(String)

    public var syllable: Syllable? {
        if case .syllable(let s) = self { return s }
        return nil
    }
}

/// 選字結果中的一段：從第 start 格開始、佔 length 格的一個詞（或字元）。
public struct WalkNode: Equatable {
    public let start: Int
    public let length: Int
    /// 詞庫裡的詞；直接輸入的字元為 nil。
    public let word: UInt32?
    public let text: String
    public var end: Int { start + length }
}

/// 直接輸入的字元之後，下一個詞的上下文（同建模型時的切段規則，見 CorpusCounter.processDocument）：
/// - 數字、英文字母（半形或全形）：不知道前文（noContext）。例如「10 歲」的「歲」不算句首，
///   不然句首常見的「遂」會蓋過「歲」（2026-12-02 使用者回報）。
/// - 半形空白：沿用它前面的情況（「3 月」）。
/// - 其他（標點、全形空白、符號）：句子邊界。
/// before 是這個字元之前的上下文（詞、句子邊界或 noContext）。
func contextAfterLiteral(_ text: String, before: UInt32) -> UInt32 {
    if text == " " { return before == LanguageModel.noContext ? LanguageModel.noContext : LanguageModel.boundary }
    let scalars = text.unicodeScalars
    if scalars.count == 1, isAlphanumeric(scalars.first!.value) { return LanguageModel.noContext }
    return LanguageModel.boundary
}

/// 組字區開頭的上下文：只有一個音節（沒有其他字）時不知道前文，只看字頻；其他情況是句子邊界。
/// 單打一個字常是插入或改字，不一定在句首。用句首的統計會選出維基條目開頭常見的字，
/// 例如 ㄘˊ 是「雌」（雌魚、雌鳥）不是「詞」、ㄞˋ 是「艾」不是「愛」（2026-12-04 使用者決定改成看字頻）。
/// 打第二個字之後，第一個字照舊以句首計算。
func leadingContext(_ tokens: [Token]) -> UInt32 {
    tokens.count == 1 && tokens[0].syllable != nil ? LanguageModel.noContext : LanguageModel.boundary
}

/// 選字結果裡，在 position 之前的上下文：剛好結束在那裡的詞，或依直接輸入的字元推得的邊界。
/// position 是 0 時是 start（組字區開頭的上下文，見 leadingContext）；落在某個詞中間時是句子邊界。
func contextAt(_ walk: [WalkNode], _ position: Int, start: UInt32 = LanguageModel.boundary) -> UInt32 {
    if position == 0 { return start }
    var context = start
    for node in walk {
        if node.end > position { break }
        context = node.word ?? contextAfterLiteral(node.text, before: context)
        if node.end == position { return context }
    }
    return LanguageModel.boundary
}

/// 同 CorpusCounter.isAlphanumeric：半形與全形的數字、英文字母。
private func isAlphanumeric(_ c: UInt32) -> Bool {
    switch c {
    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0xFF10...0xFF19, 0xFF21...0xFF3A, 0xFF41...0xFF5A: return true
    default: return false
    }
}

/// 使用者手動選定的詞，重新選字時必須保留。
public struct Pin: Equatable {
    public var start: Int
    public var length: Int
    public var word: UInt32
    public var end: Int { start + length }
}

/// 候選字詞。
public struct Candidate: Equatable {
    public let start: Int
    public let length: Int
    /// 詞庫裡的詞；nil 表示符號候選（選了就直接換掉該格的符號）。
    public let word: UInt32?
    public let text: String

    public init(start: Int, length: Int, word: UInt32?, text: String) {
        self.start = start
        self.length = length
        self.word = word
        self.text = text
    }

    /// 候選字視窗上顯示的文字（空白看不見，改用文字說明）。
    public var displayText: String {
        switch text {
        case " ": return "半形空白"
        case "\u{3000}": return "全形空白"
        default: return text
        }
    }
}

/// 讓使用者習慣影響選字的介面（見 UserModel）。
public protocol ScoreAdjuster: AnyObject {
    func bonus(prev: UInt32, word: UInt32, key: ReadingKey) -> Float
}

/// 整句選字：在所有可能的斷詞組合中，找出語言模型分數最高的一條路徑（Viterbi）。
public struct Decoder {
    public let lm: LanguageModel
    public weak var adjuster: ScoreAdjuster?
    /// 每個讀音只拿前幾名候選詞參與整句計算，避免太慢；候選清單仍會列出全部。
    public var singleCharBeam = 40
    public var phraseBeam = 12

    public init(lm: LanguageModel, adjuster: ScoreAdjuster? = nil) {
        self.lm = lm
        self.adjuster = adjuster
    }

    struct LatticeNode {
        let start: Int
        let length: Int
        let word: UInt32?
        let literal: String?
        let key: ReadingKey?
        let weight: Float
        var end: Int { start + length }
    }

    /// 每個節點保留幾種「前一個詞」的狀態（二階搜尋的寬度）。
    public var statesPerNode = 6

    /// 搜尋狀態：走到某節點、且前一個詞是 prevWord 時的最佳分數。
    struct State {
        var score: Float
        var prevWord: UInt32
        var backNode: Int32
        var backState: Int32
    }

    public func decode(_ tokens: [Token], pins: [Pin] = [], context: UInt32 = LanguageModel.boundary) -> [WalkNode] {
        // 組字區只有一個音節時不知道前文（見 leadingContext）。
        let context = context == LanguageModel.boundary ? leadingContext(tokens) : context
        let n = tokens.count
        guard n > 0 else { return [] }
        let nodes = buildLattice(tokens, pins: pins)
        var endsAt = [[Int]](repeating: [], count: n + 1)
        for (i, node) in nodes.enumerated() { endsAt[node.end].append(i) }

        // 二階搜尋：分數同時考慮前一個詞（雙連詞）與前前一個詞（隔詞搭配）。
        // nodes 已依起點排序，處理到某節點時，所有結束在它起點的前驅都已算完。
        var states = [[State]](repeating: [], count: nodes.count)
        var candidates: [State] = []
        for (j, node) in nodes.enumerated() {
            if node.start == 0 {
                // 直接輸入的字元：狀態裡的 prevWord 存的是「它後面的詞」要用的上下文（見下面）。
                let prevWord = node.literal.map { contextAfterLiteral($0, before: context) } ?? context
                states[j] = [State(score: score(node, prev: context, prev2: LanguageModel.boundary),
                                   prevWord: prevWord, backNode: -1, backState: -1)]
                continue
            }
            candidates.removeAll(keepingCapacity: true)
            for m in endsAt[node.start] where !states[m].isEmpty {
                let prevNode = nodes[m]
                // 前一格是直接輸入的字元時，上下文記在它的狀態裡：標點之後是句子邊界，數字、英文之後不知道前文。
                let prevWord = prevNode.word ?? states[m][0].prevWord
                var bestScore = -Float.greatestFiniteMagnitude
                var bestIndex = 0
                for (k, st) in states[m].enumerated() {
                    let prev2 = prevNode.word == nil ? LanguageModel.boundary : st.prevWord
                    let s = st.score + (node.word.map { lm.skip(prev2, $0) } ?? 0)
                    if s > bestScore {
                        bestScore = s
                        bestIndex = k
                    }
                }
                candidates.append(State(score: bestScore + score(node, prev: prevWord, prev2: LanguageModel.boundary),
                                        prevWord: prevWord, backNode: Int32(m), backState: Int32(bestIndex)))
            }
            if let literal = node.literal {
                // 直接輸入的字元之後重新開始，只需保留最好的一條。
                // 狀態裡的 prevWord 改存「它後面的詞」要用的上下文。
                if var top = candidates.max(by: { $0.score < $1.score }) {
                    top.prevWord = contextAfterLiteral(literal, before: top.prevWord)
                    states[j] = [top]
                }
            } else {
                candidates.sort { $0.score > $1.score }
                states[j] = Array(candidates.prefix(statesPerNode))
            }
        }

        var lastNode = -1
        var lastScore = -Float.greatestFiniteMagnitude
        for m in endsAt[n] {
            if let top = states[m].first, top.score > lastScore {
                lastScore = top.score
                lastNode = m
            }
        }
        guard lastNode >= 0 else { return fallbackWalk(tokens) }
        var path: [Int] = []
        var cur = lastNode
        var st = 0
        while cur >= 0 {
            path.append(cur)
            let s = states[cur][st]
            cur = Int(s.backNode)
            st = Int(s.backState)
        }
        return path.reversed().map { i in
            let node = nodes[i]
            return WalkNode(start: node.start, length: node.length, word: node.word,
                            text: node.literal ?? lm.words[Int(node.word!)])
        }
    }

    private func score(_ node: LatticeNode, prev: UInt32, prev2: UInt32) -> Float {
        guard let word = node.word, let key = node.key else { return 0 }
        var s = lm.logProb(prev, word) + node.weight + lm.skip(prev2, word)
        if let adjuster { s += adjuster.bonus(prev: prev, word: word, key: key) }
        return s
    }

    func buildLattice(_ tokens: [Token], pins: [Pin]) -> [LatticeNode] {
        let n = tokens.count
        var nodes: [LatticeNode] = []
        func allowed(_ start: Int, _ length: Int, _ word: UInt32?) -> Bool {
            for p in pins where start < p.end && p.start < start + length {
                if !(p.start == start && p.length == length && p.word == word) { return false }
            }
            return true
        }
        for i in 0..<n {
            if case .literal(let text) = tokens[i] {
                nodes.append(LatticeNode(start: i, length: 1, word: nil, literal: text, key: nil, weight: 0))
                continue
            }
            var syllables: [UInt16] = []
            for len in 1...min(lm.maxPhraseLength, n - i) {
                guard let s = tokens[i + len - 1].syllable else { break }
                syllables.append(s.code)
                let key = ReadingKey(syllables)
                let (entries, hasLonger) = lm.lookup(syllables)
                // 沒有以這串音節開頭的更長詞時，就不必再往後延伸。
                if entries.isEmpty {
                    if hasLonger { continue } else { break }
                }
                let beam = len == 1 ? singleCharBeam : phraseBeam
                var taken = 0
                for e in entries where taken < beam {
                    guard allowed(i, len, e.word) else { continue }
                    nodes.append(LatticeNode(start: i, length: len, word: e.word, literal: nil, key: key, weight: e.readingWeight))
                    taken += 1
                }
                // 被釘選的詞就算不在前幾名也要放進去。
                for p in pins where p.start == i && p.length == len {
                    if !nodes.contains(where: { $0.start == i && $0.length == len && $0.word == p.word }),
                       let e = entries.first(where: { $0.word == p.word }) {
                        nodes.append(LatticeNode(start: i, length: len, word: e.word, literal: nil, key: key, weight: e.readingWeight))
                    }
                }
                if !hasLonger { break }
            }
        }
        return nodes
    }

    /// 理論上不會發生（每個音節都至少有一個字）；保險起見逐字取第一名。
    private func fallbackWalk(_ tokens: [Token]) -> [WalkNode] {
        tokens.enumerated().map { i, token in
            switch token {
            case .literal(let text):
                return WalkNode(start: i, length: 1, word: nil, text: text)
            case .syllable(let s):
                let e = lm.entries(for: ReadingKey([s.code])).first
                return WalkNode(start: i, length: 1, word: e?.word, text: e.map { lm.words[Int($0.word)] } ?? "?")
            }
        }
    }

    /// 候選清單。游標在字前面時列出「從游標開始」的詞（長詞在前）；游標在最後時只列出最後一個字。
    /// 同長度依上下文分數排序。該位置是符號時，列出它的全形／半形與同一個鍵上的其他符號。
    public func candidates(_ tokens: [Token], cursor: Int, walk: [WalkNode]) -> [Candidate] {
        let n = tokens.count
        guard n > 0 else { return [] }
        let position = cursor < n ? cursor : n - 1
        if case .literal(let symbol) = tokens[position] {
            return Punctuation.alternatives(for: symbol).map { Candidate(start: position, length: 1, word: nil, text: $0) }
        }
        var spans: [(start: Int, length: Int)] = []
        if cursor < n {
            guard tokens[cursor].syllable != nil else { return [] }
            var len = 0
            while len < lm.maxPhraseLength, cursor + len < n, tokens[cursor + len].syllable != nil { len += 1 }
            for l in stride(from: len, through: 1, by: -1) { spans.append((cursor, l)) }
        } else {
            guard tokens[n - 1].syllable != nil else { return [] }
            spans.append((n - 1, 1))
        }
        var result: [Candidate] = []
        for span in spans {
            let key = ReadingKey(tokens[span.start..<(span.start + span.length)].compactMap { $0.syllable?.code })
            let entries = lm.entries(for: key)
            if entries.isEmpty { continue }
            // 前一個詞：選字結果中剛好結束在這個位置的詞（直接輸入的字元依 contextAfterLiteral）；
            // 開頭依 leadingContext；沒有的話是句子邊界。
            let prev = contextAt(walk, span.start, start: leadingContext(tokens))
            let ranked = entries.map { e -> (LexiconEntry, Float) in
                var s = lm.logProb(prev, e.word) + e.readingWeight
                if let adjuster { s += adjuster.bonus(prev: prev, word: e.word, key: key) }
                return (e, s)
            }.sorted { $0.1 > $1.1 }
            for (e, _) in ranked {
                result.append(Candidate(start: span.start, length: span.length, word: e.word, text: lm.words[Int(e.word)]))
            }
        }
        return result
    }
}
