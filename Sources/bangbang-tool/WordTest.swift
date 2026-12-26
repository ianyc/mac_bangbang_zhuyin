import BangbangEngine
import Foundation

/// 一次只打一個詞、用詞庫裡的其他讀音打、單獨打四個字以上的詞，加模型前後對的比例。
///
/// 評測句都是整句，注音也都用最常見的讀音，這幾種情況變差時，整句正確率看不出來。
/// 例如 2026-12-24 發現「媽媽」打 ㄇㄚ ㄇㄚ˙ 會變「媽嗎」、單獨打「一元復始」會變「議員復駛」。
struct WordTest {
    private struct Case {
        let item: Evaluator.Item
        let context: String
        /// 要看的那個詞在 item 裡的位置。
        let span: Range<Int>
        let usual: Bool
    }

    let evaluator: Evaluator
    let model: String
    /// 每種情況列出幾個變差最多的詞。
    let show: Int

    func run(_ items: [Evaluator.Item], contexts: [String]) throws {
        let words = evaluator.lm.words
        var alone: [Case] = [], following: [Case] = [], inside: [Case] = []
        for (item, context) in zip(items, contexts) {
            guard let parts = evaluator.segments(of: item.expected) else { continue }
            let text = Array(item.expected)
            var at = 0
            for part in parts {
                let span = at..<(at + words[Int(part)].count)
                at = span.upperBound
                guard span.count > 1 else { continue }
                let word = String(text[span]), before = context + String(text[..<span.lowerBound])
                let usual = Array(item.syllables[span])
                // 建模型時已經扣分的讀音不算（「那邊」唸 ㄋㄚˇ ㄅㄧㄢ）：打這個音的人不是要打這個詞。
                let others = evaluator.readings(of: part).filter { key in
                    key.syllables != usual && evaluator.lm.entries(for: key).contains { $0.word == part && $0.readingWeight == 0 }
                }
                for reading in [usual] + others.map(\.syllables) {
                    let single = (expected: word, syllables: reading)
                    alone.append(Case(item: single, context: "", span: 0..<span.count, usual: reading == usual))
                    following.append(Case(item: single, context: before, span: 0..<span.count, usual: reading == usual))
                    if reading == usual { continue }
                    var syllables = item.syllables
                    syllables.replaceSubrange(span, with: reading)
                    inside.append(Case(item: (item.expected, syllables), context: context, span: span, usual: false))
                }
            }
        }
        try report("只打一個詞，沒有前文", alone)
        try report("只打一個詞，看得到前文", following)
        try report("整句，其中一個詞用其他讀音", inside)

        // 同音的詞取最常用的一個。
        var idioms: [Case] = []
        for (key, entries) in evaluator.lm.lexicon where key.codes.count >= 4 {
            guard let best = entries.max(by: { evaluator.lm.logUnigram[Int($0.word)] < evaluator.lm.logUnigram[Int($1.word)] }) else { continue }
            let word = words[Int(best.word)]
            if word.count == key.codes.count { idioms.append(Case(item: (word, key.syllables), context: "", span: 0..<word.count, usual: true)) }
        }
        idioms.sort { ($0.item.expected, $0.item.syllables.description) < ($1.item.expected, $1.item.syllables.description) }
        try report("詞庫裡四個字以上的詞，單獨打", idioms)
    }

    private func report(_ title: String, _ cases: [Case]) throws {
        let inputs = cases.map { ModelInput(tokens: $0.item.syllables.map { .syllable($0) }, context: $0.context) }
        let outputs = try NeuralRunner.predict(inputs, model: model)
        let items = cases.map(\.item)
        let plain = evaluator.convert(items), merged = evaluator.convert(items, weight: CharacterScores.modelWeight) { CharacterScores(outputs[$0], for: inputs[$0], weight: $1) }
        func right(_ results: [String]) -> [Bool] {
            zip(cases, results).map { Evaluator.isCorrect(String(Array($0.item.expected)[$0.span]), String(Array($1)[$0.span])) }
        }
        let before = right(plain), after = right(merged)
        print("== \(title)")
        for (name, usual) in [("常用讀音", true), ("其他讀音", false)] {
            let pick = cases.indices.filter { cases[$0].usual == usual }
            if pick.isEmpty { continue }
            func share(_ r: [Bool]) -> Double { 100 * Double(pick.filter { r[$0] }.count) / Double(pick.count) }
            print(String(format: "%@ %d 個：現在的引擎 %.2f%%，加模型 %.2f%%", name, pick.count, share(before), share(after)))
            var worse: [String: (count: Int, example: String)] = [:]
            for i in pick where before[i] && !after[i] {
                let c = cases[i]
                let name = String(Array(c.item.expected)[c.span]) + "（" + c.item.syllables[c.span].map(\.description).joined(separator: " ") + "）"
                worse[name, default: (0, String(Array(merged[i])[c.span]))].count += 1
            }
            for (name, w) in worse.sorted(by: { ($0.value.count, $1.key) > ($1.value.count, $0.key) }).prefix(show) {
                print("  \(name)→\(w.example)　\(w.count) 次")
            }
        }
    }
}
