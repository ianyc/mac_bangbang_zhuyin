@testable import BangbangEngine
import XCTest

/// 神經網路模型的結果接進組字區（ModelInput、CharacterScores、InputSession.apply）。用假的模型輸出，不需要模型檔。
final class ModelScoreTests: XCTestCase {
    /// 假的模型：每個要選字的格列出那個音的所有字，對數機率查表，沒寫的是 -5。
    private func output(for input: ModelInput, _ logProb: [String: Float], _ lm: LanguageModel) -> ModelOutput {
        input.cells.map { cell in
            guard case .syllable(let code) = cell else { return [] }
            return lm.entries(for: ReadingKey([code]))
                .map { (scalar: lm.words[Int($0.word)].unicodeScalars.first!.value, logProb: logProb[lm.words[Int($0.word)]] ?? -5) }
                .sorted { $0.logProb > $1.logProb }
        }
    }

    /// 讓假的模型算一次並套用，回傳有沒有套用。
    @discardableResult
    private func runModel(_ session: InputSession, _ logProb: [String: Float]) -> Bool {
        guard let input = session.modelInput else { return false }
        return session.apply(output(for: input, logProb, session.lm), for: input)
    }

    /// 打 ㄏㄠˇ ㄋㄧˇ，讓模型算，把 ㄋㄧˇ 改選成 choice（nil 表示不改），送出。
    @discardableResult
    private func typeHaoNi(_ session: InputSession, model: [String: Float]?, choice: String? = nil) -> String {
        type(session, "cl3su3")
        if let model { XCTAssertTrue(runModel(session, model)) }
        if let choice {
            _ = session.handle(.down)
            let index = session.candidateList!.items.firstIndex { $0.text == choice }!
            _ = session.handle(.character(Character(String(index + 1)), shift: false))
        }
        return session.handle(.enter).commit
    }

    private let difficult: [String: Float] = ["越": -0.1, "月": -3, "難": -0.1, "南": -8, "用": 0]

    // MARK: - 交給模型的內容

    func testInputEncoding() {
        let ni = Syllable("ㄋㄧˇ")!
        func character(_ c: String) -> ModelInput.Cell { .character(UInt16(c.unicodeScalars.first!.value)) }
        let input = ModelInput(tokens: [.literal("1"), .literal("2"), .syllable(ni), .literal("，"), .literal("，")],
                               context: "上一行\n今天 20 度ABC哈哈")
        XCTAssertEqual(input.cells, [character("今"), character("天"), .character(0x20), .character(1), .character(0x20), character("度"),
                                     .character(2), character("哈"), character("哈"), .character(1), .syllable(ni.code), character("，")],
                       "只看最後一行；數字、英文各併成一格，國字不併")
        XCTAssertEqual(input.positions, [9, 9, 10, 11, 11])

        let long = ModelInput(tokens: [.syllable(ni)], context: String(repeating: "你好", count: 20))
        XCTAssertEqual(long.cells.count, ModelInput.contextLimit + 1)
        XCTAssertEqual(ModelInput(tokens: [.literal("3"), .syllable(ni)], context: "12").cells, [.character(1), .character(1), .syllable(ni.code)],
                       "前文和組字區的數字不併在一起")
    }

    /// 選定的詞當成已知的字，不再讓模型選。
    func testPinnedWordsAreKnownCharacters() {
        let lm = makeLM()
        let tokens = Syllable.parseReading("ㄋㄧˇ ㄏㄠˇ ㄩㄝˋ")!.map { Token.syllable($0) }
        let hello = UInt32(lm.words.firstIndex(of: "你好")!)
        let input = ModelInput(tokens: tokens, pins: [Pin(start: 0, length: 2, word: hello)], words: lm.words)
        XCTAssertEqual(input.cells, [.character(0x4F60), .character(0x597D), .syllable(Syllable("ㄩㄝˋ")!.code)])
    }

    /// 前文：自己送出的字會接上去；按鍵交給 App 之後就不知道前面是什麼了。
    func testPrecedingTextFollowsCommits() {
        let session = InputSession(lm: makeLM())
        type(session, "su3cl3")
        _ = session.handle(.enter)
        XCTAssertEqual(session.precedingText, "你好")
        type(session, "m,4")
        _ = session.handle(.escape)
        XCTAssertEqual(session.precedingText, "你好", "取消組字不影響前面的字")
        _ = session.handle(.numpad("1"))
        XCTAssertEqual(session.precedingText, "你好1", "直接送出的字也算")
        XCTAssertFalse(session.handle(.left).handled)
        XCTAssertEqual(session.precedingText, "", "游標移走了")
        type(session, "su3")
        _ = session.commitAll()
        XCTAssertEqual(session.precedingText, "", "切換 App 或輸入法")
    }

    /// 只打一個音：前面沒有字時照舊看字頻，不問模型；前面有字時才用模型。
    func testLoneSyllableAsksOnlyWithPrecedingText() {
        let session = InputSession(lm: makeLM())
        type(session, "m,4")
        XCTAssertNil(session.modelInput)
        XCTAssertEqual(session.handle(.enter).commit, "月")
        type(session, "m,4")
        XCTAssertTrue(runModel(session, ["越": -0.1, "月": -6]))
        XCTAssertEqual(session.markedText, "越")
        _ = session.handle(.escape)
        _ = session.handle(.option(","))
        XCTAssertNil(session.modelInput, "沒有要選的字")
    }

    // MARK: - 套用結果

    /// 之後增加、刪除、送出最前面的字，每格的分數跟著移動；還沒算到的格只看語言模型。
    func testScoresFollowEdits() {
        let session = InputSession(lm: makeLM())
        type(session, "m,4s06m/4")
        XCTAssertEqual(session.markedText, "越南用")
        XCTAssertTrue(runModel(session, difficult))
        XCTAssertEqual(session.markedText, "越難用")
        XCTAssertNil(session.modelInput, "算過了")
        _ = session.handle(.home)
        XCTAssertNil(session.modelInput, "移動游標不用重算")
        type(session, "m,4")
        XCTAssertEqual(session.markedText, "月越難用")
        _ = session.handle(.backspace)
        XCTAssertEqual(session.markedText, "越難用")
        _ = session.handle(.forwardDelete)
        XCTAssertEqual(session.markedText, "難用")

        let short = InputSession(lm: makeLM())
        short.maxCompositionLength = 3
        type(short, "m,4s06m/4")
        XCTAssertTrue(runModel(short, difficult))
        XCTAssertEqual(type(short, "su3").last?.commit, "越")
        XCTAssertEqual(short.markedText, "難用你")
        XCTAssertEqual(short.precedingText, "越", "送出的字變成前文")
    }

    /// 模型算完時組字區已經變了：不套用。
    func testStaleResultIsIgnored() {
        let session = InputSession(lm: makeLM())
        type(session, "m,4s06")
        let old = session.modelInput!
        type(session, "m/4")
        XCTAssertFalse(session.apply(output(for: old, difficult, session.lm), for: old))
        XCTAssertEqual(session.markedText, "越南用")
        XCTAssertTrue(runModel(session, difficult))
        XCTAssertEqual(session.markedText, "越難用")
        _ = session.handle(.enter)
        XCTAssertNil(session.modelInput)
        XCTAssertFalse(session.apply(output(for: old, difficult, session.lm), for: old), "已經送出")
    }

    /// 正在選候選字時不換字，關掉候選窗之後再套用。
    func testResultWaitsForCandidateWindow() {
        let session = InputSession(lm: makeLM())
        type(session, "m,4s06m/4")
        _ = session.handle(.down)
        XCTAssertFalse(runModel(session, difficult))
        XCTAssertEqual(session.markedText, "越南用")
        _ = session.handle(.escape)
        XCTAssertTrue(runModel(session, difficult))
        XCTAssertEqual(session.markedText, "越難用")
    }

    /// 候選清單也照模型的分數排。
    func testCandidatesUseScores() {
        let decoder = Decoder(lm: makeLM())
        let tokens = [Token.syllable(Syllable("ㄋㄧˇ")!)]
        func order(_ scores: CharacterScores?) -> [String] {
            decoder.candidates(tokens, cursor: 1, walk: decoder.decode(tokens, scores: scores), scores: scores).map(\.text)
        }
        XCTAssertEqual(order(nil), ["你", "妳"])
        XCTAssertEqual(order(CharacterScores(cells: [[0x59B3: -0.1, 0x4F60: -8]], missing: -20)), ["妳", "你"])
        XCTAssertEqual(order(CharacterScores(cells: [[:]], missing: -20)), ["你", "妳"], "還沒算到")
    }

    // MARK: - 成語、詞庫裡的其他讀音

    /// 「媽媽」可以打 ㄇㄚ ㄇㄚ 或 ㄇㄚ ㄇㄚ˙，「媽」單獨只有 ㄇㄚ；詞庫也收「那邊」唸 ㄋㄚˇ ㄅㄧㄢ。
    private func makeReadingLM() -> LanguageModel {
        let unigram: [(String, Float)] = [
            ("<s>", -30), ("媽", -9), ("嗎", -7), ("媽媽", -8), ("那", -5), ("哪", -7), ("邊", -8), ("那邊", -8), ("哪邊", -11),
            ("抱", -9), ("爆", -9), ("薪", -11), ("心", -7), ("救", -9), ("火", -8), ("抱薪救火", -17), ("泥", -10), ("尼", -9), ("菩薩", -11), ("泥菩薩", -16),
        ]
        let words = unigram.map(\.0)
        let lexicon: [String: [(String, Float)]] = [
            "ㄇㄚ": [("媽", 0)], "ㄇㄚ˙": [("嗎", 0)], "ㄇㄚ ㄇㄚ": [("媽媽", 0)], "ㄇㄚ ㄇㄚ˙": [("媽媽", 0)],
            "ㄋㄚˋ": [("那", log(0.8))], "ㄋㄚˇ": [("哪", 0), ("那", log(0.05))], "ㄅㄧㄢ": [("邊", 0)],
            "ㄋㄚˋ ㄅㄧㄢ": [("那邊", 0)], "ㄋㄚˇ ㄅㄧㄢ": [("那邊", 0), ("哪邊", 0)],
            "ㄅㄠˋ": [("抱", 0), ("爆", 0)], "ㄒㄧㄣ": [("心", 0), ("薪", 0)], "ㄐㄧㄡˋ": [("救", 0)], "ㄏㄨㄛˇ": [("火", 0)],
            "ㄅㄠˋ ㄒㄧㄣ ㄐㄧㄡˋ ㄏㄨㄛˇ": [("抱薪救火", 0)],
            "ㄋㄧˊ": [("尼", 0), ("泥", 0)], "ㄆㄨˊ ㄙㄚˋ": [("菩薩", 0)], "ㄋㄧˊ ㄆㄨˊ ㄙㄚˋ": [("泥菩薩", 0)],
        ]
        var table: [ReadingKey: [LexiconEntry]] = [:]
        for (reading, list) in lexicon {
            table[ReadingKey(Syllable.parseReading(reading)!)] = list.map { LexiconEntry(word: UInt32(words.firstIndex(of: $0.0)!), readingWeight: $0.1) }
        }
        return LanguageModel(words: words, logUnigram: unigram.map(\.1), logBackoff: words.map { _ in 0 },
                             bigramStart: [UInt32](repeating: 0, count: words.count + 1), bigramNext: [], bigramLogProb: [], lexicon: table)
    }

    /// 整句選字的結果；cells 是每格模型給的分數（已經乘上權重），沒寫的字是 -40。
    private func decode(_ reading: String, _ cells: [[Character: Float]], _ lm: LanguageModel) -> String {
        let table = cells.map { Dictionary(uniqueKeysWithValues: $0.map { ($0.unicodeScalars.first!.value, $1) }) }
        return Decoder(lm: lm).decode(Syllable.parseReading(reading)!.map { .syllable($0) }, scores: CharacterScores(cells: table, missing: -40))
            .map(\.text).joined()
    }

    /// 訓練時少抽的讀音，模型少扣一些分；模型非常確定時還是聽模型的。
    func testRareReadingsAreCorrected() {
        let lm = makeReadingLM()
        func lift(_ word: String, _ reading: String) -> Float {
            let entries = lm.entries(for: ReadingKey(Syllable.parseReading(reading)!))
            return lm.readingLift[entries.firstIndex { lm.words[Int($0.word)] == word }!]
        }
        // 抽樣的比例：e⁻⁵ 再降到十分之一，大約 0.067%；假設至少有 20% 的人這樣打。
        XCTAssertEqual(lift("媽媽", "ㄇㄚ ㄇㄚ˙"), log(0.2 / 0.000673), accuracy: 0.01)
        XCTAssertEqual(lift("媽媽", "ㄇㄚ ㄇㄚ"), 0)
        XCTAssertEqual(lift("媽", "ㄇㄚ"), 0)
        XCTAssertEqual(lift("那邊", "ㄋㄚˇ ㄅㄧㄢ"), 0, "ㄋㄚˇ 是「哪」，照模型的意見")

        XCTAssertEqual(decode("ㄇㄚ ㄇㄚ˙", [["媽": 0], ["嗎": 0, "媽": -15]], lm), "媽媽")
        XCTAssertEqual(decode("ㄇㄚ ㄇㄚ˙", [["媽": 0], ["嗎": 0, "媽": -30]], lm), "媽嗎")
        XCTAssertEqual(decode("ㄋㄚˇ ㄅㄧㄢ", [["哪": 0, "那": -6], ["邊": 0]], lm), "哪邊")
        XCTAssertEqual(Decoder(lm: lm).decode(Syllable.parseReading("ㄋㄚˇ ㄅㄧㄢ")!.map { .syllable($0) }).map(\.text), ["那邊"], "沒有模型時照舊")
    }

    /// 四個字以上的詞，模型不扣分；三個字的照扣。候選清單和選字記憶用同樣的分數。
    func testLongWordsAreNotPenalized() {
        let lm = makeReadingLM()
        XCTAssertEqual(decode("ㄅㄠˋ ㄒㄧㄣ ㄐㄧㄡˋ ㄏㄨㄛˇ", [["爆": 0, "抱": -20], ["心": 0], ["救": 0], ["火": 0]], lm), "抱薪救火")
        XCTAssertEqual(decode("ㄋㄧˊ ㄆㄨˊ ㄙㄚˋ", [["尼": 0, "泥": -3], ["菩": 0], ["薩": 0]], lm), "泥菩薩")
        XCTAssertEqual(decode("ㄋㄧˊ ㄆㄨˊ ㄙㄚˋ", [["尼": 0, "泥": -20], ["菩": 0], ["薩": 0]], lm), "尼菩薩")

        let session = InputSession(lm: lm)
        type(session, "1l4vup ru.4cji3")
        XCTAssertTrue(runModel(session, ["爆": -0.1, "抱": -9, "心": -0.1, "薪": -9]))
        XCTAssertEqual(session.markedText, "抱薪救火")
        _ = session.handle(.home)
        let candidates = session.composition.candidates()
        func gap(_ text: String) -> Float { session.composition.modelGap(candidates.first { $0.text == text }!)! }
        XCTAssertEqual(gap("抱薪救火"), 0)
        XCTAssertEqual(gap("抱"), 17.8, accuracy: 0.01)
    }

    // MARK: - 選字記憶

    private let prefersCommon: [String: Float] = ["你": -1, "妳": -4]
    private let insistsOnCommon: [String: Float] = ["你": -0.01, "妳": -9]

    /// 同樣的情況再打一次，一定照使用者選的，不管模型怎麼想；模型比選字當時更不同意很多時，聽模型的。
    func testMemoryBeatsModelInTheSameSituation() {
        let lm = makeLM()
        let session = InputSession(lm: lm, userModel: UserModel(lm: lm, fileURL: nil))
        XCTAssertEqual(typeHaoNi(session, model: prefersCommon), "好你")
        XCTAssertEqual(typeHaoNi(session, model: prefersCommon, choice: "妳"), "好妳")
        XCTAssertEqual(typeHaoNi(session, model: prefersCommon), "好妳")
        XCTAssertEqual(typeHaoNi(session, model: insistsOnCommon), "好你")
        XCTAssertEqual(typeHaoNi(session, model: prefersCommon), "好妳", "沒有改選，記憶還在")
        XCTAssertEqual(typeHaoNi(session, model: prefersCommon, choice: "你"), "好你")
        XCTAssertEqual(typeHaoNi(session, model: prefersCommon), "好你", "改選回來，一次就換掉")
    }

    /// 選字當時還沒有模型的記憶（0.3.x 留下的）：除非模型非常不同意，否則照選。
    func testMemoryFromBeforeTheModel() {
        let lm = makeLM()
        let session = InputSession(lm: lm, userModel: UserModel(lm: lm, fileURL: nil))
        XCTAssertEqual(typeHaoNi(session, model: nil, choice: "妳"), "好妳")
        XCTAssertEqual(typeHaoNi(session, model: nil), "好妳")
        XCTAssertEqual(typeHaoNi(session, model: prefersCommon), "好妳")
        XCTAssertEqual(typeHaoNi(session, model: insistsOnCommon), "好你")
        XCTAssertEqual(typeHaoNi(session, model: insistsOnCommon, choice: "妳"), "好妳")
        XCTAssertEqual(typeHaoNi(session, model: insistsOnCommon), "好妳", "再選一次就記下模型的差距")
    }

    /// 模型的差距存進記憶檔的上下文記錄，重新載入後照用；取最大的一次。
    func testModelGapIsSaved() throws {
        let lm = makeLM()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bangbang-memory-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("user-model.json")
        let memory = UserModel(lm: lm, fileURL: url)
        let session = InputSession(lm: lm, userModel: memory)
        typeHaoNi(session, model: prefersCommon, choice: "妳")
        typeHaoNi(session, model: ["你": -1, "妳": -2], choice: "妳")
        memory.waitUntilSaved()
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let contextual = json["contextual"] as! [String: [String: Double]], unigram = json["unigram"] as! [String: [String: Double]]
        XCTAssertEqual(contextual["好\t妳\tㄋㄧˇ"]?["modelGap"], 6, "(-1 - -4) × 權重 2")
        XCTAssertEqual(unigram["妳\tㄋㄧˇ"]?.keys.sorted(), ["count", "lastUsed"])

        let reloaded = InputSession(lm: lm, userModel: UserModel(lm: lm, fileURL: url))
        XCTAssertEqual(typeHaoNi(reloaded, model: prefersCommon), "好妳")
    }
}
