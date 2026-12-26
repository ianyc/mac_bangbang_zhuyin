import BangbangEngine
import Foundation

/// 把中文句子轉成注音（評測用），以及計算選字正確率。
final class Evaluator {
    let lm: LanguageModel
    let decoder: Decoder
    private var readingsOfWord: [UInt32: [ReadingKey]] = [:]
    private var singleWeight: [UInt32: [UInt16: Float]] = [:]
    private var wordIndex: [String: UInt32] = [:]
    private let trie: ScalarTrie

    init(lm: LanguageModel) {
        self.lm = lm
        self.decoder = Decoder(lm: lm)
        for (key, entries) in lm.lexicon {
            for e in entries {
                readingsOfWord[e.word, default: []].append(key)
                if key.codes.count == 1 { singleWeight[e.word, default: [:]][key.codes[0]] = e.readingWeight }
            }
        }
        // 讀音依音節排序，同分時固定選第一個，評測結果才能重現（雜湊表順序每次執行都不同）。
        for w in readingsOfWord.keys { readingsOfWord[w]!.sort { $0.codes.lexicographicallyPrecedes($1.codes) } }
        for (i, w) in lm.words.enumerated() where i > 0 { wordIndex[w] = UInt32(i) }
        trie = ScalarTrie(words: Array(lm.words))
    }

    /// 詞庫裡這個詞的所有讀音，依音節排序。
    func readings(of word: UInt32) -> [ReadingKey] { readingsOfWord[word] ?? [] }

    /// 以詞庫斷詞後，每個詞取最常見的讀音。
    func reading(of text: String) -> [Syllable]? {
        guard let words = segments(of: text) else { return nil }
        var result: [Syllable] = []
        for w in words {
            guard let keys = readingsOfWord[w] else { return nil }
            let chosen = keys.max { a, b in score(a, w) < score(b, w) }!
            result.append(contentsOf: chosen.syllables)
        }
        return result
    }

    /// 以詞庫斷詞：詞頻乘積最大的一種切法。
    func segments(of text: String) -> [UInt32]? {
        let scalars = Array(text.unicodeScalars.map(\.value))
        let n = scalars.count
        guard n > 0 else { return nil }
        var best = [Float](repeating: -.greatestFiniteMagnitude, count: n + 1)
        var from = [Int](repeating: 0, count: n + 1)
        var word = [UInt32](repeating: 0, count: n + 1)
        best[0] = 0
        for i in 0..<n where best[i] > -.greatestFiniteMagnitude {
            var node: Int32 = 0
            var j = i
            while j < n, let next = trie.child(node, scalars[j]) {
                node = next
                j += 1
                let w = trie.terminal[Int(node)]
                if w >= 0, readingsOfWord[UInt32(w)] != nil {
                    let s = best[i] + lm.logUnigram[Int(w)]
                    if s > best[j] {
                        best[j] = s
                        from[j] = i
                        word[j] = UInt32(w)
                    }
                }
            }
        }
        guard best[n] > -.greatestFiniteMagnitude else { return nil }
        var words: [UInt32] = []
        var k = n
        while k > 0 {
            words.append(word[k])
            k = from[k]
        }
        return words.reversed()
    }

    /// 詞的讀音取「每個字在該讀音下的權重總和」最高者。
    private func score(_ key: ReadingKey, _ word: UInt32) -> Float {
        if key.codes.count == 1 { return singleWeight[word]?[key.codes[0]] ?? 0 }
        let chars = Array(lm.words[Int(word)])
        var s: Float = 0
        for (i, code) in key.codes.enumerated() where i < chars.count {
            if let c = wordIndex[String(chars[i])] { s += singleWeight[c]?[code] ?? -5 }
        }
        return s
    }

    func convert(_ syllables: [Syllable]) -> String {
        decoder.decode(syllables.map { .syllable($0) }).map(\.text).joined()
    }

    struct Result {
        var sentences = 0
        var exact = 0
        var chars = 0
        var correctChars = 0
        var failures: [(expected: String, got: String, reading: String)] = []
        /// 整句選字花的時間（不含中文轉注音與比對）。
        var decodeSeconds = 0.0

        var charAccuracy: Double { chars == 0 ? 0 : Double(correctChars) / Double(chars) }
        var sentenceAccuracy: Double { sentences == 0 ? 0 : Double(exact) / Double(sentences) }
    }

    /// 他／她／它要看使用者想指誰；台／臺兩種寫法都正確。選哪個都不算錯。
    static func equivalent(_ a: Character, _ b: Character) -> Bool {
        let groups: [Set<Character>] = [["他", "她", "它", "牠"], ["台", "臺"]]
        return a == b || groups.contains { $0.contains(a) && $0.contains(b) }
    }

    /// 測試句檔：每行一句；可用「句子 | 注音」指定讀音（音節以空白分隔）。# 開頭為註解。
    func testItems(lines: [String], limit: Int = .max) -> [Item] {
        var items: [Item] = []
        for line in lines.prefix(limit) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let parts = trimmed.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            let expected = parts[0]
            let syllables: [Syllable]?
            if parts.count == 2 { syllables = Syllable.parseReading(parts[1]) } else { syllables = reading(of: expected) }
            guard let syllables, syllables.count == expected.count else {
                info("無法轉成注音：\(expected)")
                continue
            }
            items.append((expected, syllables))
        }
        return items
    }

    func evaluate(lines: [String], limit: Int = .max) -> Result {
        var result = Result()
        for (expected, syllables) in testItems(lines: lines, limit: limit) {
            let decodeStart = Date()
            let got = convert(syllables)
            result.decodeSeconds += Date().timeIntervalSince(decodeStart)
            result.sentences += 1
            result.chars += expected.count
            let same = zip(expected, got).filter { Evaluator.equivalent($0, $1) }.count
            result.correctChars += same
            if same == expected.count {
                result.exact += 1
            } else {
                result.failures.append((expected, got, syllables.map(\.description).joined(separator: " ")))
            }
        }
        return result
    }

    typealias Item = (expected: String, syllables: [Syllable])
    /// 第幾句、權重多少時的模型分數。
    typealias ScoreSource = (_ item: Int, _ weight: Float) -> CharacterScores

    /// PyTorch 對一個測試檔的分數（scripts/neural/evaluate.py --scores 產生）：
    /// UInt32 每格幾個字；接著每一格依序是那麼多個 Unicode 碼（UInt32）和對數機率（Float）。
    static func scoreFile(_ path: String, for items: [Item]) throws -> [ModelOutput] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
        return data.withUnsafeBytes { raw in
            let count = Int(raw.loadUnaligned(as: UInt32.self))
            var at = 4
            return items.map { item in
                item.syllables.map { _ in
                    defer { at += count * 8 }
                    var cell: [(scalar: UInt32, logProb: Float)] = []
                    for k in 0..<count {
                        let value = raw.loadUnaligned(fromByteOffset: at + (count + k) * 4, as: Float.self)
                        // 不是候選字的格子補 -1e9。
                        if value < -1e8 { break }
                        cell.append((raw.loadUnaligned(fromByteOffset: at + k * 4, as: UInt32.self), value))
                    }
                    return cell
                }
            }
        }
    }

    /// 把模型分數加進整句選字後的結果，用所有核心計算。
    func convert(_ items: [Item], weight: Float = 0, scores: ScoreSource? = nil) -> [String] {
        var results = [String](repeating: "", count: items.count)
        let size = 256
        results.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let output = buffer
            nonisolated(unsafe) let scores = scores
            DispatchQueue.concurrentPerform(iterations: (items.count + size - 1) / size) { part in
                for i in (part * size)..<min((part + 1) * size, items.count) {
                    output[i] = decoder.decode(items[i].syllables.map { .syllable($0) }, scores: scores?(i, weight)).map(\.text).joined()
                }
            }
        }
        return results
    }

    static func isCorrect(_ expected: String, _ got: String) -> Bool {
        expected.count == got.count && zip(expected, got).allSatisfy { equivalent($0, $1) }
    }
}
