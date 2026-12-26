import BangbangEngine
import Foundation

/// 讀取語料，斷詞後統計單詞與雙連詞次數。
final class CorpusCounter {
    let trie: ScalarTrie
    let segmentScore: [Float]
    let maxWordLength: Int
    /// 每隔幾篇保留一篇不拿來訓練，作為評測用。
    let heldoutEvery: Int
    let heldoutLimit: Int

    private(set) var unigram: [UInt64]
    private(set) var bigram: [UInt64: UInt32] = [:]
    /// 隔一個詞的詞對次數：(前前詞, 詞)。
    private(set) var skip: [UInt64: UInt32] = [:]
    private(set) var heldout: [String] = []
    private(set) var documents = 0
    private(set) var tokens: UInt64 = 0

    private var isWordChar = [Bool](repeating: false, count: 0x40000)
    private var best: [Float] = []
    private var from: [Int32] = []
    private var fromWord: [Int32] = []
    private var path: [Int32] = []

    init(dictionary: SourceDictionary, heldoutEvery: Int = 100, heldoutLimit: Int = 20000) {
        trie = ScalarTrie(words: dictionary.words)
        maxWordLength = dictionary.maxWordLength
        self.heldoutEvery = heldoutEvery
        self.heldoutLimit = heldoutLimit
        unigram = [UInt64](repeating: 0, count: dictionary.words.count)
        // 斷詞用小麥注音的詞頻（未出現的詞當 0.5 次）。
        let total = dictionary.occurrences.reduce(0, +) + 0.5 * Double(dictionary.words.count)
        segmentScore = dictionary.occurrences.map { Float(log(($0 + 0.5) / total)) }
        for scalar in 0..<UInt32(isWordChar.count) where trie.isSingleCharWord(scalar) { isWordChar[Int(scalar)] = true }
    }

    func process(file url: URL, stripPTTHeader: Bool) throws {
        let reader = try CorpusReader(file: url, stripPTTHeader: stripPTTHeader)
        reader.forEachDocument { scalars, start in
            documents += 1
            processDocument(scalars, from: start, heldout: documents % heldoutEvery == 0)
            if documents % 200_000 == 0 {
                FileHandle.standardError.write("  \(documents) 篇，\(tokens) 個詞，\(bigram.count) 組雙連詞\n".data(using: .utf8)!)
            }
        }
    }

    /// 以「不在詞庫裡的字元」（標點、英數、空白）切成小段，每段斷詞後計數。
    private func processDocument(_ scalars: [UInt32], from start: Int, heldout isHeldout: Bool) {
        var runStart = -1
        let n = scalars.count
        var i = start
        while i <= n {
            let ok = i < n && scalars[i] < UInt32(isWordChar.count) && isWordChar[Int(scalars[i])]
            if ok {
                if runStart < 0 { runStart = i }
            } else if runStart >= 0 {
                // 緊接在數字或英文後面的段落（如「8月31日」「3 月 2 日」的「月」）不是句子開頭。
                var before = runStart - 1
                while before >= start, scalars[before] == 0x20 { before -= 1 }
                let attached = before >= start && isAlphanumeric(scalars[before])
                if isHeldout {
                    let len = i - runStart
                    if !attached, len >= 4, len <= 30, heldout.count < heldoutLimit {
                        var s = String.UnicodeScalarView()
                        for k in runStart..<i { s.append(Unicode.Scalar(scalars[k])!) }
                        heldout.append(String(s))
                    }
                } else {
                    countRun(scalars, runStart, i, startsSentence: !attached)
                }
                runStart = -1
            }
            i += 1
        }
    }

    private func isAlphanumeric(_ c: UInt32) -> Bool {
        switch c {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0xFF10...0xFF19, 0xFF21...0xFF3A, 0xFF41...0xFF5A: return true
        default: return false
        }
    }

    private func countRun(_ scalars: [UInt32], _ s: Int, _ e: Int, startsSentence: Bool) {
        let len = e - s
        let negInf = -Float.greatestFiniteMagnitude
        if best.count < len + 1 {
            best = [Float](repeating: negInf, count: len + 1)
            from = [Int32](repeating: 0, count: len + 1)
            fromWord = [Int32](repeating: 0, count: len + 1)
        }
        best[0] = 0
        for k in 1...len { best[k] = negInf }
        for i in 0..<len where best[i] > negInf {
            var node: Int32 = 0
            var j = i
            while j < len, j - i < maxWordLength, let next = trie.child(node, scalars[s + j]) {
                node = next
                j += 1
                let w = trie.terminal[Int(node)]
                if w >= 0 {
                    let score = best[i] + segmentScore[Int(w)]
                    if score > best[j] {
                        best[j] = score
                        from[j] = Int32(i)
                        fromWord[j] = w
                    }
                }
            }
        }
        path.removeAll(keepingCapacity: true)
        var k = len
        while k > 0 {
            path.append(fromWord[k])
            k = Int(from[k])
        }
        var prev: UInt32 = LanguageModel.boundary
        var prev2: UInt32 = LanguageModel.boundary
        var first = true
        for w in path.reversed() {
            let word = UInt32(w)
            unigram[Int(word)] += 1
            if !first || startsSentence { bigram[UInt64(prev) << 32 | UInt64(word), default: 0] += 1 }
            first = false
            if prev2 != LanguageModel.boundary { skip[UInt64(prev2) << 32 | UInt64(word), default: 0] += 1 }
            prev2 = prev
            prev = word
        }
        tokens += UInt64(path.count)
    }
}
