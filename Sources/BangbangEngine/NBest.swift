import Foundation

/// 一條完整的選字結果與它的分數（實驗用，見 Decoder.nbest）。
public struct ScoredWalk {
    public let walk: [WalkNode]
    /// 整條路徑的分數，算法同 decode：雙連詞 + 讀音比例 + 隔詞搭配。
    public let score: Float
    /// 其中讀音比例的部分。
    public let readingWeight: Float
    public var text: String { walk.map(\.text).joined() }
}

extension Decoder {
    /// 分數最高的前 count 個整句（文字不重複）。給開發工具做重新評分的實驗用，輸入法不會用到。
    /// 每個節點保留分數最高的 count×2 條部分路徑；decode 則是每個前驅只留最好的一條，
    /// 所以兩者的第一名偶爾會不同。不支援釘選與使用者記憶。
    public func nbest(_ tokens: [Token], count: Int, context: UInt32 = LanguageModel.boundary) -> [ScoredWalk] {
        let context = context == LanguageModel.boundary ? leadingContext(tokens) : context
        let n = tokens.count
        guard n > 0, count > 0 else { return [] }
        let nodes = buildLattice(tokens, pins: [])
        var endsAt = [[Int]](repeating: [], count: n + 1)
        for (i, node) in nodes.enumerated() { endsAt[node.end].append(i) }
        let keep = count * 2

        // 部分路徑：State 的意義同 decode（prevWord 是這個節點前一個詞；直接輸入的字元存的是它後面要用的上下文）。
        var hyps = [[State]](repeating: [], count: nodes.count)
        var pool: [State] = []
        for (j, node) in nodes.enumerated() {
            if node.start == 0 {
                let prevWord = node.literal.map { contextAfterLiteral($0, before: context) } ?? context
                hyps[j] = [State(score: score(node, prev: context, prev2: LanguageModel.boundary),
                                 prevWord: prevWord, backNode: -1, backState: -1)]
                continue
            }
            pool.removeAll(keepingCapacity: true)
            for m in endsAt[node.start] {
                let prevNode = nodes[m]
                // 前一格是詞時，這一段的分數只和那個詞有關，算一次就好。
                let shared = prevNode.word.map { score(node, prev: $0, prev2: LanguageModel.boundary) }
                for (k, h) in hyps[m].enumerated() {
                    let prevWord = prevNode.word ?? h.prevWord
                    let prev2 = prevNode.word == nil ? LanguageModel.boundary : h.prevWord
                    var s = h.score + (node.word.map { lm.skip(prev2, $0) } ?? 0)
                    s += shared ?? score(node, prev: prevWord, prev2: LanguageModel.boundary)
                    let next = node.literal.map { contextAfterLiteral($0, before: prevWord) } ?? prevWord
                    pool.append(State(score: s, prevWord: next, backNode: Int32(m), backState: Int32(k)))
                }
            }
            pool.sort { $0.score > $1.score }
            hyps[j] = Array(pool.prefix(keep))
        }

        var finals: [(node: Int, hyp: Int, score: Float)] = []
        for m in endsAt[n] {
            for (k, h) in hyps[m].enumerated() { finals.append((m, k, h.score)) }
        }
        finals.sort { $0.score > $1.score }
        var result: [ScoredWalk] = []
        var seen = Set<String>()
        for f in finals {
            var path: [Int] = []
            var cur = f.node
            var k = f.hyp
            while cur >= 0 {
                path.append(cur)
                let h = hyps[cur][k]
                cur = Int(h.backNode)
                k = Int(h.backState)
            }
            path.reverse()
            let walk = path.map { i -> WalkNode in
                let node = nodes[i]
                return WalkNode(start: node.start, length: node.length, word: node.word,
                                text: node.literal ?? lm.words[Int(node.word!)])
            }
            let text = walk.map(\.text).joined()
            guard seen.insert(text).inserted else { continue }
            result.append(ScoredWalk(walk: walk, score: f.score,
                                     readingWeight: path.reduce(0) { $0 + nodes[$1].weight }))
            if result.count == count { break }
        }
        return result
    }

    /// 一條選字結果的分數，算法同 decode（不含使用者記憶）。用來核對 nbest，以及替不在 nbest 裡的結果補分數。
    public func pathScore(_ tokens: [Token], _ walk: [WalkNode], context: UInt32 = LanguageModel.boundary) -> ScoredWalk {
        var prev = context == LanguageModel.boundary ? leadingContext(tokens) : context
        var prev2 = LanguageModel.boundary
        var total: Float = 0
        var weights: Float = 0
        for node in walk {
            guard let word = node.word else {
                prev = contextAfterLiteral(node.text, before: prev)
                prev2 = LanguageModel.boundary
                continue
            }
            let key = ReadingKey(tokens[node.start..<node.end].compactMap { $0.syllable?.code })
            let weight = lm.entries(for: key).first { $0.word == word }?.readingWeight ?? 0
            total += lm.logProb(prev, word) + weight + lm.skip(prev2, word)
            weights += weight
            prev2 = prev
            prev = word
        }
        return ScoredWalk(walk: walk, score: total, readingWeight: weights)
    }
}
