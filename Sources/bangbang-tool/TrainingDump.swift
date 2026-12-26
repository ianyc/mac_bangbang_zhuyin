import BangbangEngine
import Foundation

/// 把語料轉成訓練「注音直接轉國字」模型的資料（設計文件 5.5）。
///
/// 輸出資料夾：
/// - `tokens.bin`：每格兩個 UInt16。
///   - 國字：字元碼、音節代碼（最高位元 1 表示這個字是一個詞的開頭）。
///   - 其他字元：字元碼、0。連續的數字併成一格 `number`，連續的英文字母併成一格 `letters`，連續相同的符號併成一格。
///   - 換行與文章結尾：0、0。
/// - `chunks.bin`：每段兩個 UInt32（開始的格數、長度）。每段最多 maxLength 格，結尾一定在詞的邊界。
/// - `lexicon.tsv`：音節代碼、注音、字、讀音比例（log）、單詞機率（log）。多字詞裡才有的讀音比例是空的。
/// - `sources.tsv`：每個語料檔的路徑、在 tokens.bin 與 chunks.bin 裡的範圍（開始、結束）。
///
/// 每 100 篇留 1 篇不輸出，規則和建模型時相同（CorpusCounter），所以保留句不會出現在訓練資料裡。
final class TrainingDump {
    static let number: UInt16 = 1
    static let letters: UInt16 = 2
    static let wordStart: UInt16 = 0x8000
    /// 組字區最多 30 格。
    static let maxLength = 30

    private struct Choice {
        let codes: [UInt16]
        /// 選到這個或前面任何一個讀音的機率。
        let cumulative: Float
    }

    /// 單獨成詞時的讀音比例。次要讀音多半用在多字詞裡（都市、愛好、方便），單獨出現時很少，
    /// 所以和整體的比例不同；也有幾個是打字時的讀音和字典不同（嘛、什、仔）。
    private static let standalone: [String: [String: Float]] = [
        "著": ["ㄓㄜ˙": 0.95, "ㄓㄠˊ": 0.03, "ㄓㄨˋ": 0.015, "ㄓㄨㄛˊ": 0.005],
        "了": ["ㄌㄜ˙": 0.985, "ㄌㄧㄠˇ": 0.015],
        "還": ["ㄏㄞˊ": 0.95, "ㄏㄨㄢˊ": 0.05],
        "都": ["ㄉㄡ": 0.99, "ㄉㄨ": 0.01],
        "好": ["ㄏㄠˇ": 0.985, "ㄏㄠˋ": 0.015],
        "更": ["ㄍㄥˋ": 0.99, "ㄍㄥ": 0.01],
        "分": ["ㄈㄣ": 0.95, "ㄈㄣˋ": 0.05],
        "便": ["ㄅㄧㄢˋ": 0.98, "ㄆㄧㄢˊ": 0.02],
        "少": ["ㄕㄠˇ": 0.98, "ㄕㄠˋ": 0.02],
        "應": ["ㄧㄥ": 0.9, "ㄧㄥˋ": 0.1],
        "當": ["ㄉㄤ": 0.9, "ㄉㄤˋ": 0.1],
        "種": ["ㄓㄨㄥˇ": 0.9, "ㄓㄨㄥˋ": 0.1],
        "重": ["ㄓㄨㄥˋ": 0.85, "ㄔㄨㄥˊ": 0.15],
        "相": ["ㄒㄧㄤ": 0.85, "ㄒㄧㄤˋ": 0.15],
        "三": ["ㄙㄢ": 0.995, "ㄙㄢˋ": 0.005],
        "將": ["ㄐㄧㄤ": 0.985, "ㄐㄧㄤˋ": 0.015],
        "落": ["ㄌㄨㄛˋ": 0.95, "ㄌㄠˋ": 0.03, "ㄌㄚˋ": 0.02],
        "子": ["ㄗˇ": 0.9, "ㄗ˙": 0.1],
        "們": ["ㄇㄣ˙": 0.9, "ㄇㄣˊ": 0.1],
        "嘛": ["ㄇㄚ˙": 0.85, "ㄇㄚˊ": 0.15],
        "什": ["ㄕㄣˊ": 0.8, "ㄕㄜˊ": 0.15, "ㄕˊ": 0.05],
        "仔": ["ㄗㄞˇ": 0.8, "ㄗˇ": 0.2],
    ]
    /// 單獨的「得」：動詞或形容詞後面（跑得快）、必須（我得走了）、取得（得獎）。
    private static let deComplement = distribution(["ㄉㄜ˙": 0.94, "ㄉㄜˊ": 0.04, "ㄉㄟˇ": 0.02])
    private static let deMust = distribution(["ㄉㄟˇ": 0.7, "ㄉㄜˊ": 0.2, "ㄉㄜ˙": 0.1])
    private static let deObtain = distribution(["ㄉㄜˊ": 0.7, "ㄉㄜ˙": 0.2, "ㄉㄟˇ": 0.1])
    private static let deStart = distribution(["ㄉㄟˇ": 0.45, "ㄉㄜˊ": 0.45, "ㄉㄜ˙": 0.1])
    private static let beforeMust = Set("我你妳您他她它牠們就還也都總必非又只才可須仍卻便定".unicodeScalars.map(\.value))
    private static let afterObtain = Set("獎牌分名冠第標主以於一二三兩".unicodeScalars.map(\.value))
    /// 單獨的「地」：兩個字以上的詞後面、還有下文（慢慢地走）多半是副詞；其他多半是名詞。
    private static let diAdverb = distribution(["ㄉㄜ˙": 0.93, "ㄉㄧˋ": 0.07])
    private static let diAfterSingle = distribution(["ㄉㄧˋ": 0.7, "ㄉㄜ˙": 0.3])
    private static let diNoun = distribution(["ㄉㄧˋ": 0.9, "ㄉㄜ˙": 0.1])

    private static func distribution(_ table: [String: Float]) -> [Choice] {
        let keys = table.keys.sorted()
        return distribution(keys.map { [Syllable($0)!.code] }, keys.map { table[$0]! })
    }

    private static func distribution(_ codes: [[UInt16]], _ weights: [Float]) -> [Choice] {
        let total = weights.reduce(0, +)
        var sum: Float = 0
        return zip(codes, weights).map { c, w in
            sum += w / total
            return Choice(codes: c, cumulative: sum)
        }
    }

    private let lm: LanguageModel
    private let trie: ScalarTrie
    private var de = -1, di = -1
    private var choices: [[Choice]]
    private var isWordChar = [Bool](repeating: false, count: 0x10000)

    /// curated：讀音比例是手動設定的字（data/reading-weights.txt）。
    init(lm: LanguageModel, curated: Set<String>) {
        self.lm = lm
        trie = ScalarTrie(words: Array(lm.words))
        choices = [[Choice]](repeating: [], count: lm.words.count)
        var singleWeight: [UInt32: [UInt16: Float]] = [:]
        var readings: [UInt32: [ReadingKey]] = [:]
        var charIndex: [String: UInt32] = [:]
        for (i, w) in lm.words.enumerated() where i > 0 && w.count == 1 { charIndex[w] = UInt32(i) }
        for (key, entries) in lm.lexicon {
            for e in entries {
                readings[e.word, default: []].append(key)
                if key.codes.count == 1 { singleWeight[e.word, default: [:]][key.codes[0]] = e.readingWeight }
            }
        }
        // 有好幾個讀音的詞，照讀音比例抽籤（ReadingLift.damped）。評測的注音固定用比例最高的讀音（Evaluator.reading），
        // 但是使用者會打其他讀音，訓練時也要看過。多字詞的比例是用單字的推的，常常太低，選字時由 ReadingLift 修正；
        // 這裡的算法要和它一致。
        for (word, keys) in readings {
            let chars = Array(lm.words[Int(word)])
            let sorted = keys.sorted { $0.codes.lexicographicallyPrecedes($1.codes) }
            let weights = sorted.map { key -> Float in
                if key.codes.count == 1 { return exp(singleWeight[word]?[key.codes[0]] ?? 0) }
                var s: Float = 0
                for (i, code) in key.codes.enumerated() where i < chars.count {
                    if let c = charIndex[String(chars[i])] { s += singleWeight[c]?[code] ?? ReadingLift.missingWeight }
                }
                return exp(s)
            }
            // 沒有手動設定比例的單字，次要讀音是依順位給的預設值（「吃」有三分之一是 ㄐㄧˊ），門檻要高一點。
            let guessed = chars.count == 1 && !curated.contains(String(chars[0]))
            choices[Int(word)] = TrainingDump.distribution(sorted.map(\.codes), ReadingLift.damped(weights, below: guessed ? 0.45 : ReadingLift.rareLimit))
        }
        // 常用的破音字單獨成詞時，用訓練專用的比例（見 standalone）。
        for (char, table) in TrainingDump.standalone {
            if let c = charIndex[char] { choices[Int(c)] = TrainingDump.distribution(table) }
        }
        de = charIndex["得"].map(Int.init) ?? -1
        di = charIndex["地"].map(Int.init) ?? -1
        for scalar in 0..<UInt32(isWordChar.count) {
            guard let node = trie.child(0, scalar) else { continue }
            let w = trie.terminal[Int(node)]
            if w >= 0, !choices[Int(w)].isEmpty { isWordChar[Int(scalar)] = true }
        }
    }

    /// 音節和字的對照表：單字的讀音，加上只在多字詞裡出現的讀音（例如「東西」的 ㄒㄧ˙）。
    func lexiconTable() -> String {
        var table: [UInt16: [String: Float?]] = [:]
        for (key, entries) in lm.lexicon where key.codes.count > 1 {
            for e in entries {
                for (code, char) in zip(key.codes, lm.words[Int(e.word)]) { table[code, default: [:]].updateValue(nil, forKey: String(char)) }
            }
        }
        for (key, entries) in lm.lexicon where key.codes.count == 1 {
            for e in entries { table[key.codes[0], default: [:]].updateValue(e.readingWeight, forKey: lm.words[Int(e.word)]) }
        }
        var charIndex: [String: Int] = [:]
        for (i, w) in lm.words.enumerated() where i > 0 && w.count == 1 { charIndex[w] = i }
        var out = ""
        for code in table.keys.sorted() {
            for (char, weight) in table[code]!.sorted(by: { $0.key < $1.key }) {
                let unigram = charIndex[char].map { "\(lm.logUnigram[$0])" } ?? ""
                out += "\(code)\t\(Syllable(code: code).description)\t\(char)\t\(weight.map { "\($0)" } ?? "")\t\(unigram)\n"
            }
        }
        return out
    }

    /// 一批文章的輸出。
    struct Output {
        var tokens: [UInt16] = []
        var chunks: [UInt32] = []
        var syllables = 0
    }

    /// 處理一批文章；seed 相同時結果相同。
    func process(_ reader: CorpusReader, _ offsets: ArraySlice<Int>, seed: UInt64) -> Output {
        var out = Output()
        var random = SplitMix(state: seed)
        var scalars: [UInt32] = []
        for offset in offsets {
            let start = reader.readDocument(at: offset, into: &scalars)
            let first = out.tokens.count / 2
            append(scalars, from: start, to: &out, &random)
            addChunks(first, &out, &random)
        }
        return out
    }

    private func append(_ scalars: [UInt32], from start: Int, to out: inout Output, _ random: inout SplitMix) {
        var i = start
        let n = scalars.count
        var last: UInt16 = 0  // 前一格的字元碼；前一格是國字時為 0xFFFF
        func literal(_ c: UInt16) {
            if c == last { return }
            out.tokens.append(c)
            out.tokens.append(0)
            last = c
        }
        while i < n {
            let c = scalars[i]
            if c < 0x10000, isWordChar[Int(c)] {
                var end = i + 1
                while end < n, scalars[end] < 0x10000, isWordChar[Int(scalars[end])] { end += 1 }
                appendRun(scalars, i, end, &out, &random)
                last = 0xFFFF
                i = end
                continue
            }
            switch c {
            case 10: literal(0)
            case 0x30...0x39, 0xFF10...0xFF19: literal(TrainingDump.number)
            case 0x41...0x5A, 0x61...0x7A, 0xFF21...0xFF3A, 0xFF41...0xFF5A: literal(TrainingDump.letters)
            case 0x20, 0x3000, 0xA0: literal(0x20)
            case 0..<0x20: break
            default: literal(c < 0x10000 ? UInt16(c) : 0xFFFD)
            }
            i += 1
        }
        if last != 0 { literal(0) }
    }

    /// 連續的國字：斷詞（和 Evaluator.reading 相同，取單詞機率乘積最大的）後輸出每個字和讀音。
    private func appendRun(_ scalars: [UInt32], _ s: Int, _ e: Int, _ out: inout Output, _ random: inout SplitMix) {
        let len = e - s
        let negInf = -Float.greatestFiniteMagnitude
        var best = [Float](repeating: negInf, count: len + 1)
        var from = [Int32](repeating: 0, count: len + 1)
        var word = [Int32](repeating: 0, count: len + 1)
        best[0] = 0
        for i in 0..<len where best[i] > negInf {
            var node: Int32 = 0
            var j = i
            while j < len, let next = trie.child(node, scalars[s + j]) {
                node = next
                j += 1
                let w = trie.terminal[Int(node)]
                if w >= 0, !choices[Int(w)].isEmpty {
                    let score = best[i] + lm.logUnigram[Int(w)]
                    if score > best[j] {
                        best[j] = score
                        from[j] = Int32(i)
                        word[j] = w
                    }
                }
            }
        }
        var path: [(start: Int, word: Int)] = []
        var k = len
        while k > 0 {
            path.append((Int(from[k]), Int(word[k])))
            k = Int(from[k])
        }
        path.reverse()
        for (k, (start, w)) in path.enumerated() {
            var options = choices[w]
            if w == de || w == di {
                let before = start > 0 ? scalars[s + start - 1] : nil
                let after = start + 1 < len ? scalars[s + start + 1] : nil
                if w == de {
                    options = before == nil ? TrainingDump.deStart
                        : TrainingDump.beforeMust.contains(before!) ? TrainingDump.deMust
                        : after.map(TrainingDump.afterObtain.contains) == true ? TrainingDump.deObtain : TrainingDump.deComplement
                } else {
                    let previousLength = k > 0 ? start - path[k - 1].start : 0
                    options = previousLength == 0 || after == nil ? TrainingDump.diNoun
                        : previousLength == 1 ? TrainingDump.diAfterSingle : TrainingDump.diAdverb
                }
            }
            var choice = options[options.count - 1]
            if options.count > 1 {
                let r = random.unit()
                choice = options.first { r < $0.cumulative } ?? choice
            }
            for (i, code) in choice.codes.enumerated() {
                out.tokens.append(UInt16(scalars[s + start + i]))
                out.tokens.append(i == 0 ? code | TrainingDump.wordStart : code)
            }
            out.syllables += choice.codes.count
        }
    }

    /// 把一篇文章切成一段一段，模擬組字區：
    /// - 三成是一個短句（到下一個標點、空白或英數為止），和評測的句子相同。
    /// - 其他是隨機長度，可以跨過標點。常在句子中間結束（使用者還沒打完），下一段就從句子中間開始（前半句已經送出）。
    private func addChunks(_ first: Int, _ out: inout Output, _ random: inout SplitMix) {
        let end = out.tokens.count / 2
        func code(_ i: Int) -> UInt16 { out.tokens[2 * i + 1] }
        func isBreak(_ i: Int) -> Bool { out.tokens[2 * i] == 0 && code(i) == 0 }
        var i = first
        while i < end {
            // 開頭的標點、空白、英數大多略過（九成）。
            if code(i) == 0, isBreak(i) || random.unit() < 0.9 {
                i += 1
                continue
            }
            let phraseOnly = random.unit() < 0.3
            let limit = phraseOnly ? TrainingDump.maxLength : 4 + Int(random.unit() * Float(TrainingDump.maxLength - 3))
            var j = i
            var syllables = 0
            while j < end, j - i < limit, !isBreak(j), !(phraseOnly && code(j) == 0) {
                if code(j) != 0 { syllables += 1 }
                j += 1
            }
            // 退回詞的邊界。
            var cut = j
            while cut > i + 1, cut < end, code(cut) != 0, code(cut) & TrainingDump.wordStart == 0 { cut -= 1 }
            if cut > i + 1 { j = cut }
            if syllables >= 2, syllables * 2 >= j - i {
                out.chunks.append(UInt32(i))
                out.chunks.append(UInt32(j - i))
            }
            i = max(j, i + 1)
        }
    }
}

/// 用所有核心把語料檔轉成訓練資料，寫進 directory。文章照順序輸出，重跑的結果相同。
/// heldout 為 true 時改成只輸出保留文章（每 heldoutEvery 篇的最後一篇），用來監看訓練與調整參數。
func writeTrainingData(lm: LanguageModel, curated: Set<String>, files: [String], directory: URL, heldout: Bool,
                       heldoutEvery: Int = 100) throws {
    let start = Date()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    func create(_ name: String) throws -> FileHandle {
        let url = directory.appendingPathComponent(name)
        try Data().write(to: url)
        return try FileHandle(forWritingTo: url)
    }
    let dump = TrainingDump(lm: lm, curated: curated)
    try dump.lexiconTable().write(to: directory.appendingPathComponent("lexicon.tsv"), atomically: true, encoding: .utf8)
    let tokenFile = try create("tokens.bin"), chunkFile = try create("chunks.bin")
    var sources = ""
    var documents = 0, tokens = 0, chunks = 0, syllables = 0
    var batchSeed: UInt64 = 0
    let batchSize = 500, group = ProcessInfo.processInfo.activeProcessorCount * 4
    for path in files {
        let reader = try CorpusReader(file: URL(fileURLWithPath: path), stripPTTHeader: path.lowercased().contains("ptt"))
        var kept: [Int] = []
        for offset in reader.documentOffsets() {
            documents += 1
            if (documents % heldoutEvery == 0) == heldout { kept.append(offset) }
        }
        let firstToken = tokens, firstChunk = chunks
        let batches = stride(from: 0, to: kept.count, by: batchSize).map { kept[$0..<min($0 + batchSize, kept.count)] }
        for first in stride(from: 0, to: batches.count, by: group) {
            let current = batches[first..<min(first + group, batches.count)]
            var outputs = [TrainingDump.Output](repeating: .init(), count: current.count)
            outputs.withUnsafeMutableBufferPointer { buffer in
                nonisolated(unsafe) let results = buffer
                DispatchQueue.concurrentPerform(iterations: current.count) { i in
                    results[i] = dump.process(reader, current[first + i], seed: batchSeed + UInt64(i))
                }
            }
            batchSeed += UInt64(current.count)
            for output in outputs {
                let base = UInt32(tokens)
                // 每篇的位置是相對於這一批的開頭，改成整個檔案裡的位置。
                var moved = output.chunks
                for i in stride(from: 0, to: moved.count, by: 2) { moved[i] += base }
                try output.tokens.withUnsafeBytes { try tokenFile.write(contentsOf: Data($0)) }
                try moved.withUnsafeBytes { try chunkFile.write(contentsOf: Data($0)) }
                tokens += output.tokens.count / 2
                chunks += moved.count / 2
                syllables += output.syllables
            }
        }
        sources += "\(path)\t\(firstToken)\t\(tokens)\t\(firstChunk)\t\(chunks)\n"
        info("\(path)：\(kept.count) 篇，累計 \(tokens) 格（國字 \(syllables)）、\(chunks) 段，\(Int(Date().timeIntervalSince(start))) 秒")
    }
    try sources.write(to: directory.appendingPathComponent("sources.tsv"), atomically: true, encoding: .utf8)
}

/// 簡單的亂數（SplitMix64），種子相同時結果相同。
struct SplitMix {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) }
}
