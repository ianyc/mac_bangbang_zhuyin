import BangbangEngine
import Foundation

/// 把詞庫與語料統計結果組成語言模型。
struct ModelBuilder {
    /// 語料詞頻與小麥詞頻的混合比例（越大越相信語料）。
    var corpusWeight = 0.8
    /// 出現少於這個次數的雙連詞不存，改用退回機率估計。
    var minBigramCount: UInt32 = 2
    /// 罕用讀音的機率上限（絕對值），避免「的(ㄉㄧˊ)」這類讀音蓋過真正常用的字。
    var rareReadingProbability = 1e-6
    /// 沒有資料的破音字，最常見的讀音至少要有這麼多證據，才用詞庫的多字詞估計讀音比例。
    var minReadingEvidence = 3.0
    /// 簡體字、罕用異體字的權重倍數。
    var nonBig5Penalty = 0.01
    /// 隔一個詞搭配：至少出現幾次、關聯強度（PMI）至少多少才收錄，以及加分的比例與上限。
    var minSkipCount: UInt32 = 8
    var minSkipPMI = log(20.0)
    var skipScale: Float = 0.5
    var skipCap: Float = 4

    func build(dictionary dict: SourceDictionary, counter: CorpusCounter?) -> LanguageModel {
        let v = dict.words.count
        var pUni = [Double](repeating: 0, count: v)
        let mcTotal = dict.occurrences.dropFirst().reduce(0) { $0 + $1 + 0.5 }
        for w in 1..<v { pUni[w] = (dict.occurrences[w] + 0.5) / mcTotal }
        if let counter, counter.tokens > 0 {
            let n = Double(counter.tokens)
            for w in 1..<v { pUni[w] = corpusWeight * Double(counter.unigram[w]) / n + (1 - corpusWeight) * pUni[w] }
        }
        var logUnigram = pUni.map { Float(log(max($0, 1e-13))) }
        logUnigram[0] = -30

        var logBackoff = [Float](repeating: 0, count: v)
        var bigramStart = [UInt32](repeating: 0, count: v + 1)
        var bigramNext: [UInt32] = []
        var bigramLogProb: [Float] = []

        if let counter {
            let pairs = counter.bigram.sorted { $0.key < $1.key }
            var n1 = 0.0, n2 = 0.0
            for (_, c) in pairs {
                if c == 1 { n1 += 1 } else if c == 2 { n2 += 1 }
            }
            let d = n1 + 2 * n2 > 0 ? n1 / (n1 + 2 * n2) : 0.75
            info("雙連詞種類 \(pairs.count)，折扣 D = \(String(format: "%.3f", d))")

            var historyTotal = [Double](repeating: 0, count: v)
            var historyTypes = [Double](repeating: 0, count: v)
            for (key, c) in pairs {
                let h = Int(key >> 32)
                historyTotal[h] += Double(c)
                historyTypes[h] += 1
            }
            var lambda = [Double](repeating: 1, count: v)
            for h in 0..<v where historyTotal[h] > 0 {
                lambda[h] = d * historyTypes[h] / historyTotal[h]
                logBackoff[h] = Float(log(lambda[h]))
            }
            var row = 0
            for (key, c) in pairs where c >= minBigramCount {
                let h = Int(key >> 32), w = Int(key & 0xFFFF_FFFF)
                while row < h {
                    row += 1
                    bigramStart[row] = UInt32(bigramNext.count)
                }
                let p = (Double(c) - d) / historyTotal[h] + lambda[h] * pUni[w]
                bigramNext.append(UInt32(w))
                bigramLogProb.append(Float(log(p)))
            }
            while row < v {
                row += 1
                bigramStart[row] = UInt32(bigramNext.count)
            }
            info("保留雙連詞 \(bigramNext.count) 組（次數 ≥ \(minBigramCount)）")
        } else {
            bigramStart = [UInt32](repeating: 0, count: v + 1)
        }

        var skipBoost: [UInt64: Float] = [:]
        if let counter, counter.tokens > 0 {
            let n = Double(counter.tokens)
            var historyTotal = [Double](repeating: 0, count: v)
            for (key, c) in counter.skip { historyTotal[Int(key >> 32)] += Double(c) }
            for (key, c) in counter.skip where c >= minSkipCount {
                let h = Int(key >> 32), w = Int(key & 0xFFFF_FFFF)
                let pmi = log((Double(c) / historyTotal[h]) / (Double(counter.unigram[w]) / n))
                if pmi >= minSkipPMI { skipBoost[key] = min(skipCap, skipScale * Float(pmi)) }
            }
            info("隔一個詞的搭配：收錄 \(skipBoost.count) 組")
        }

        var lexicon: [ReadingKey: [LexiconEntry]] = [:]
        for w in 1..<v {
            let word = dict.words[w]
            for reading in dict.readings[w] {
                let weight = reading.count > 1 ? phraseReadingWeight(word, reading, pUni, dict) : readingWeight(word, reading[0], pUni[w], dict)
                lexicon[ReadingKey(reading), default: []].append(LexiconEntry(word: UInt32(w), readingWeight: Float(log(weight))))
            }
        }
        return LanguageModel(words: dict.words, logUnigram: logUnigram, logBackoff: logBackoff,
                             bigramStart: bigramStart, bigramNext: bigramNext, bigramLogProb: bigramLogProb,
                             lexicon: lexicon, skipBoost: skipBoost)
    }

    /// P(讀音 | 多字詞)：沒有資料，一律當 1。只有「那」唸 ㄋㄚˇ 的詞例外，和單字「那」唸 ㄋㄚˇ 一樣低（data/reading-weights.txt）。
    /// 打 ㄋㄚˇ 是要打「哪」，但是詞庫有 46 個「那…」的詞也列了 ㄋㄚˇ，而「那邊」比「哪邊」常見得多，不扣分就一定會贏。
    /// 只扣分、不拿掉這個讀音：「那怕」這類詞只列了 ㄋㄚˇ，要留在候選清單裡。
    func phraseReadingWeight(_ word: String, _ reading: [Syllable], _ pUni: [Double], _ dict: SourceDictionary) -> Double {
        guard let na = dict.wordIndex["那"], zip(word, reading).contains(where: { $0 == "那" && $1 == ModelBuilder.na3 }) else { return 1 }
        return readingWeight("那", ModelBuilder.na3, pUni[Int(na)], dict)
    }

    private static let na3 = Syllable("ㄋㄚˇ")!

    /// P(讀音 | 字)：只對破音字有意義。
    func readingWeight(_ char: String, _ reading: Syllable, _ p: Double, _ dict: SourceDictionary) -> Double {
        let weight = baseReadingWeight(char, reading, p, dict)
        return dict.nonBig5Chars.contains(char) ? weight * nonBig5Penalty : weight
    }

    func baseReadingWeight(_ char: String, _ reading: Syllable, _ p: Double, _ dict: SourceDictionary) -> Double {
        let rare = rareProbability(p)
        if let curated = dict.curatedWeights[char] {
            return curated[reading] ?? rare
        }
        if let tiers = dict.heterophony[char] {
            if tiers[0].contains(reading) { return 1 }
            if tiers[1].contains(reading) { return max(0.5, rare) }
            if tiers[2].contains(reading) { return max(0.25, rare) }
            return rare
        }
        return estimatedReadingWeights(char, rare: rare, dict)?[reading] ?? 1
    }

    /// 沒有資料（不在讀音比例表、也不在破音字順位表）的破音字：用詞庫裡含這個字的多字詞估計各讀音的權重，
    /// 最常見的讀音是 1，其他依比例降低。不是破音字或證據太少時回傳 nil（所有讀音都當 1）。
    /// 輕聲不拿來當最常見的讀音，否則「東西 ㄒㄧ˙」這種常見的輕聲詞會把「西 ㄒㄧ」單打的權重拉下來。
    func estimatedReadingWeights(_ char: String, rare: Double, _ dict: SourceDictionary) -> [Syllable: Double]? {
        guard dict.curatedWeights[char] == nil, dict.heterophony[char] == nil, let id = dict.wordIndex[char] else { return nil }
        let readings = dict.readings[Int(id)].map { $0[0] }
        guard readings.count > 1 else { return nil }
        let evidence = dict.readingEvidence[char] ?? [:]
        func count(_ s: Syllable) -> Double { evidence[s] ?? 0 }
        let toned = readings.filter { $0.tone != 5 }
        let top = (toned.isEmpty ? readings : toned).map(count).max()!
        guard top >= minReadingEvidence else { return nil }
        return Dictionary(uniqueKeysWithValues: readings.map { ($0, min(1, max((count($0) + 1) / (top + 1), rare))) })
    }

    /// 列出因為 estimatedReadingWeights 而有讀音權重不到 0.5 的字，依字頻排序，方便抽查。
    func readingReport(dictionary dict: SourceDictionary, model lm: LanguageModel) -> String {
        struct Row {
            let char: String
            let p: Double
            let weights: [Syllable: Double]
        }
        var polyphones = 0
        var estimated: [Row] = []
        for (id, word) in dict.words.enumerated() where id > 0 && word.count == 1 && dict.readings[id].count > 1 {
            guard dict.curatedWeights[word] == nil, dict.heterophony[word] == nil else { continue }
            polyphones += 1
            let p = exp(Double(lm.logUnigram[id]))
            guard let weights = estimatedReadingWeights(word, rare: rareProbability(p), dict) else { continue }
            estimated.append(Row(char: word, p: p, weights: weights))
        }
        let lowered = estimated.filter { $0.weights.values.contains { $0 < 0.5 } }.sorted { ($1.p, $0.char) < ($0.p, $1.char) }
        var out = """
        # 破音字讀音比例的自動估計（bangbang-tool build-lm 產生，規則見 docs/DESIGN_AND_PORTING.md 4.2 節）。
        # 沒有資料的破音字 \(polyphones) 個，其中 \(estimated.count) 個有足夠的證據可以估計。
        # 下面是估計後有讀音權重不到 0.5 的 \(lowered.count) 個，依字頻排序。
        # 格式：字、字頻（每百萬詞）、各讀音「讀音=權重（證據）」，以 Tab 分隔。
        # 估得不對的字，加到 data/reading-weights.txt 就會改用那裡的比例。

        """
        for row in lowered {
            let columns = row.weights.sorted { ($1.value, $0.key.code) < ($0.value, $1.key.code) }.map { s, w in
                "\(s)=\(String(format: "%.3g", w))（\(Int(dict.readingEvidence[row.char]?[s] ?? 0))）"
            }
            out += ([row.char, String(format: "%.2f", row.p * 1e6)] + columns).joined(separator: "\t") + "\n"
        }
        return out
    }

    /// 罕用讀音的權重。
    private func rareProbability(_ p: Double) -> Double { min(0.05, rareReadingProbability / p) }
}

func info(_ message: String) {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
}
