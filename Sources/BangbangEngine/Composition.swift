import Foundation

/// 組字區：使用者已經打好、還沒送出的那一串字，包含游標與手動選字。
public final class Composition {
    public var decoder: Decoder
    public private(set) var tokens: [Token] = []
    /// 游標在第幾格之前（0...tokens.count）。
    public private(set) var cursor = 0
    public private(set) var pins: [Pin] = []
    public private(set) var walk: [WalkNode] = []
    /// 神經網路模型對每一格的分數；沒有模型時是 nil，剛打進來、還沒算到的格是空的。
    public private(set) var scores: CharacterScores?
    /// 內容（含釘選）每改一次就加一，用來判斷 scores 是不是照現在的內容算的。
    public private(set) var revision = 0

    public init(decoder: Decoder) {
        self.decoder = decoder
    }

    public var isEmpty: Bool { tokens.isEmpty }
    public var count: Int { tokens.count }
    public var text: String { walk.map(\.text).joined() }

    /// 游標前面的文字（每一格剛好對應一個字）。
    public var textBeforeCursor: String { String(text.prefix(cursor)) }
    public var textAfterCursor: String { String(text.dropFirst(cursor)) }

    public func insert(_ token: Token) { insert([token]) }

    /// 一次放進好幾格（開發工具用）。
    public func insert(_ new: [Token]) {
        // 插入點落在某個釘選詞中間時，該釘選失效。
        pins.removeAll { $0.start < cursor && cursor < $0.end }
        for i in pins.indices where pins[i].start >= cursor { pins[i].start += new.count }
        tokens.insert(contentsOf: new, at: cursor)
        // 其他格沿用上次的分數，等模型算完再換（見 apply），畫面上的字才不會跳來跳去。
        scores?.insertEmpty(new.count, at: cursor)
        cursor += new.count
        rewalk()
    }

    @discardableResult
    public func deleteBackward() -> Bool {
        guard cursor > 0 else { return false }
        remove(at: cursor - 1)
        cursor -= 1
        rewalk()
        return true
    }

    @discardableResult
    public func deleteForward() -> Bool {
        guard cursor < tokens.count else { return false }
        remove(at: cursor)
        rewalk()
        return true
    }

    private func remove(at index: Int) {
        pins.removeAll { $0.start <= index && index < $0.end }
        for i in pins.indices where pins[i].start > index { pins[i].start -= 1 }
        tokens.remove(at: index)
        scores?.remove(at: index)
    }

    @discardableResult
    public func moveCursor(to position: Int) -> Bool {
        guard position >= 0, position <= tokens.count, position != cursor else { return false }
        cursor = position
        return true
    }

    public func clear() {
        tokens = []
        cursor = 0
        pins = []
        walk = []
        scores = nil
        revision += 1
    }

    /// 換成模型剛算好的分數，重新選字。
    public func apply(_ scores: CharacterScores) {
        precondition(scores.cells.count == tokens.count)
        self.scores = scores
        walk = decoder.decode(tokens, pins: pins, scores: scores)
    }

    /// 模型給這個候選詞的分數，比最好的少多少；沒有模型的分數時是 nil。
    func modelGap(_ candidate: Candidate) -> Float? {
        scores.flatMap { decoder.modelGap(candidate, in: tokens, scores: $0) }
    }

    public func candidates() -> [Candidate] {
        decoder.candidates(tokens, cursor: cursor, walk: walk, scores: scores)
    }

    /// 手動選字：把這個詞釘在該位置，再重新計算整句。
    /// 選字位置前面的字全部固定不變；後面的字可依新的上下文重新選。
    public func select(_ candidate: Candidate) {
        guard let word = candidate.word else {
            replaceLiteral(at: candidate.start, with: candidate.text)
            return
        }
        freezeText(before: candidate.start)
        pins.removeAll { $0.start < candidate.start + candidate.length && candidate.start < $0.end }
        pins.append(Pin(start: candidate.start, length: candidate.length, word: word))
        rewalk()
    }

    /// 把某一格的符號換成另一個符號（例如「：」換成「；」）。
    /// 換的是括號時，配對的另一半也一起換，例如把『』的前半改成「，後半自動變成」。
    public func replaceLiteral(at index: Int, with text: String) {
        guard index < tokens.count, case .literal(let old) = tokens[index] else { return }
        tokens[index] = .literal(text)
        if let match = matchingBracket(of: old, at: index),
           let replacement = Brackets.counterpart(replacing: old, with: text) {
            tokens[match] = .literal(replacement)
        }
        rewalk()
    }

    /// 找出 index 位置的括號在組字區裡配對的另一半（依層數配對）。
    private func matchingBracket(of bracket: String, at index: Int) -> Int? {
        if let close = Brackets.closing[bracket] {
            var depth = 0
            for i in (index + 1)..<tokens.count {
                guard case .literal(let t) = tokens[i] else { continue }
                if t == bracket { depth += 1 }
                if t == close {
                    if depth == 0 { return i }
                    depth -= 1
                }
            }
        } else if let open = Brackets.opening[bracket] {
            var depth = 0
            for i in stride(from: index - 1, through: 0, by: -1) {
                guard case .literal(let t) = tokens[i] else { continue }
                if t == bracket { depth += 1 }
                if t == open {
                    if depth == 0 { return i }
                    depth -= 1
                }
            }
        }
        return nil
    }

    /// 把 position 之前目前顯示的字都釘住。跨過 position 的詞拆成單字釘住前半段。
    private func freezeText(before position: Int) {
        let lm = decoder.lm
        for node in walk where node.start < position {
            guard let word = node.word else { continue }  // 標點、英文本來就不會變
            if node.end <= position {
                let pin = Pin(start: node.start, length: node.length, word: word)
                if !pins.contains(pin) { pins.append(pin) }
                continue
            }
            let chars = Array(node.text)
            for i in node.start..<position {
                guard let s = tokens[i].syllable, i - node.start < chars.count else { continue }
                let char = String(chars[i - node.start])
                if let e = lm.entries(for: ReadingKey([s.code])).first(where: { lm.words[Int($0.word)] == char }) {
                    pins.append(Pin(start: i, length: 1, word: e.word))
                }
            }
        }
    }

    /// 選字結果裡，結束在 position 的那個詞（作為下一個詞的上下文）。直接輸入的字元之後是句子邊界或
    /// noContext（數字、英文之後）；組字區只有一個音節時開頭也是 noContext。見 contextAt、leadingContext。
    public func wordEnding(at position: Int) -> UInt32 {
        contextAt(walk, position, start: leadingContext(tokens))
    }

    /// 組字區太長時，把最前面的詞送出，回傳送出的文字。
    public func commitLeading(keeping maxTokens: Int) -> String {
        var committed = ""
        while tokens.count > maxTokens, let first = walk.first {
            committed += first.text
            for _ in 0..<first.length { remove(at: 0) }
            cursor = max(0, cursor - first.length)
            walk.removeFirst()
            walk = walk.map { WalkNode(start: $0.start - first.length, length: $0.length, word: $0.word, text: $0.text) }
        }
        if !committed.isEmpty { rewalk() }
        return committed
    }

    /// 內容改變後重新選字。
    private func rewalk() {
        revision += 1
        walk = decoder.decode(tokens, pins: pins, scores: scores)
    }
}
