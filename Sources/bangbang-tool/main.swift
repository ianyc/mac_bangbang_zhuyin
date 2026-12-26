import BangbangEngine
import BangbangNeural
import Carbon
import Foundation

let usage = """
用法：
  bangbang-tool build-lm --data <小麥資料夾> --weights <讀音比例檔> [--discouraged <少用字檔>] [--extra <補充讀音檔>]
                         --out <模型檔> [--heldout <檔案>] [--reading-report <檔案>] [--min-bigram N] [語料檔...]
  bangbang-tool convert [--lm <模型檔>] <注音，音節以空白分隔>
  bangbang-tool lookup  [--lm <模型檔>] <注音>
  bangbang-tool score   [--lm <模型檔>] <詞> <詞> ...
  bangbang-tool reading [--lm <模型檔>] <中文> ... | --file <測試句檔>   檔案的輸出格式是「句子 | 注音」
  bangbang-tool eval    [--lm <模型檔>] <測試句檔> [--limit N] [--show N] [--timing]
  bangbang-tool nbest   [--lm <模型檔>] <測試句檔> [--count N] [--limit N]   每句列出前 N 名整句與分數（實驗用）
  bangbang-tool merge   [--lm <模型檔>] <測試句檔> [--model <模型檔> | --scores <分數檔>] [--context <前文檔>]
                         [--weights 0.5,1,2] [--seen <檔案>] [--limit N] [--diff N]
                         神經網路模型併進整句選字後的正確率。--model 用輸入法的 GPU 推論（預設 build/bangbang.nn），
                         --scores 用 PyTorch 算好的分數；兩個都給時先比較差多少。前文檔每行是那一句前面的文字
  bangbang-tool words   [--lm <模型檔>] <測試句檔> [--model <模型檔>] [--context <前文檔>] [--limit N] [--show 10]
                         整句正確率看不出來的情況：一次只打一個詞、用詞庫裡的其他讀音打、單獨打四個字以上的詞
  bangbang-tool simulate [--lm <模型檔>] <測試句檔> [--model <模型檔>] [--context <前文檔>] [--limit N]
                         照順序打完整個檔案，選錯就改字，看選字記憶有沒有幫助
  bangbang-tool typing  [--lm <模型檔>] <測試句檔> [--model <模型檔> | --no-model] [--context <前文檔>] [--gap 0.1] [--limit 25]
                         每隔 gap 秒按一個鍵，量處理一個音節要多久、佔多少記憶體
  bangbang-tool training-data [--lm <模型檔>] --weights <讀音比例檔> --out <資料夾> [--heldout] [語料檔...]
                         轉成訓練神經網路模型的資料（實驗用）；--heldout 改成只輸出不拿來訓練的保留文章
  bangbang-tool keys    [--lm <模型檔>] [--model <模型檔>] [--context <前面的文字>] [--memory <記憶檔>] "<按鍵>"
  bangbang-tool tis     列出系統輸入方式裡的棒棒注音（是否註冊、啟用、選用）
  bangbang-tool register <輸入法 .app 路徑>
沒有指定 --lm 時，使用 repo 的 build/bangbang-v3.lm。
"""

/// 沒有指定 --lm 時用的模型檔：從這個原始檔的位置推算 repo 根目錄（同 Windows 版編譯時寫入的路徑）。
let buildDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build")
let defaultModelPath = buildDirectory.appendingPathComponent("bangbang-v3.lm").path
/// 神經網路模型（scripts/neural/export.py 產生，不在 git 裡）。
let defaultNeuralPath = buildDirectory.appendingPathComponent("bangbang.nn").path

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
    print(usage)
    exit(1)
}
args.removeFirst()

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}

func loadModel() -> LanguageModel {
    let path = option("--lm") ?? defaultModelPath
    do {
        return try LanguageModel.load(from: URL(fileURLWithPath: path))
    } catch {
        info("無法讀取模型：\(error)")
        exit(1)
    }
}

/// 前文檔：每行是那一句前面的文字，可以是空的。沒有給就都是空的。
func readContexts(_ path: String?, count: Int) throws -> [String] {
    guard let path else { return [String](repeating: "", count: count) }
    let lines = try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: "\n")
    guard lines.count >= count else {
        info("前文檔有 \(lines.count) 行，不到 \(count) 句")
        exit(1)
    }
    return Array(lines.prefix(count))
}

switch command {
case "build-lm":
    guard let data = option("--data"), let out = option("--out") else {
        print(usage)
        exit(1)
    }
    let weights = option("--weights")
    let discouraged = option("--discouraged")
    let extra = option("--extra")
    let heldoutPath = option("--heldout")
    let reportPath = option("--reading-report")
    var builder = ModelBuilder()
    if let m = option("--min-bigram"), let v = UInt32(m) { builder.minBigramCount = v }
    if let m = option("--skip-scale"), let v = Float(m) { builder.skipScale = v }
    if let m = option("--min-skip"), let v = UInt32(m) { builder.minSkipCount = v }
    if let m = option("--corpus-weight"), let v = Double(m) { builder.corpusWeight = v }
    let start = Date()
    let dict = try SourceDictionary(directory: URL(fileURLWithPath: data), curated: weights.map { URL(fileURLWithPath: $0) },
                                    discouraged: discouraged.map { URL(fileURLWithPath: $0) },
                                    extra: extra.map { URL(fileURLWithPath: $0) })
    info("詞庫：\(dict.words.count - 1) 個詞")
    var counter: CorpusCounter?
    if !args.isEmpty {
        let c = CorpusCounter(dictionary: dict)
        for path in args {
            info("讀取語料 \(path)")
            try c.process(file: URL(fileURLWithPath: path), stripPTTHeader: path.lowercased().contains("ptt"))
        }
        info("語料共 \(c.documents) 篇、\(c.tokens) 個詞，用時 \(Int(Date().timeIntervalSince(start))) 秒")
        if let heldoutPath {
            try c.heldout.joined(separator: "\n").write(toFile: heldoutPath, atomically: true, encoding: .utf8)
            info("保留 \(c.heldout.count) 句作為評測：\(heldoutPath)")
        }
        counter = c
    }
    let lm = builder.build(dictionary: dict, counter: counter)
    try lm.write(to: URL(fileURLWithPath: out))
    if let reportPath {
        try builder.readingReport(dictionary: dict, model: lm).write(toFile: reportPath, atomically: true, encoding: .utf8)
        info("破音字讀音比例的估計報告：\(reportPath)")
    }
    let size = (try? FileManager.default.attributesOfItem(atPath: out)[.size] as? Int) ?? 0
    info("已寫入 \(out)（\(size / 1_000_000) MB），總用時 \(Int(Date().timeIntervalSince(start))) 秒")

case "convert":
    let lm = loadModel()
    guard let syllables = Syllable.parseReading(args.joined(separator: " ")) else {
        info("注音格式錯誤")
        exit(1)
    }
    let decoder = Decoder(lm: lm)
    let walk = decoder.decode(syllables.map { .syllable($0) })
    print(walk.map(\.text).joined())
    print(walk.map(\.text).joined(separator: " / "))

case "lookup":
    let lm = loadModel()
    guard let syllables = Syllable.parseReading(args.joined(separator: " ")) else {
        info("注音格式錯誤")
        exit(1)
    }
    for e in lm.entries(for: ReadingKey(syllables)).prefix(20) {
        print(String(format: "%@\tunigram %.2f\t讀音權重 %.2f", lm.words[Int(e.word)], lm.logUnigram[Int(e.word)], e.readingWeight))
    }

case "score":
    // 計算一種斷詞的分數明細，例如：score --lm x.lm 越 更新 越 難 用
    let lm = loadModel()
    var index: [String: UInt32] = [:]
    for (i, w) in lm.words.enumerated() { index[w] = UInt32(i) }
    var prev = LanguageModel.boundary, prev2 = LanguageModel.boundary
    var total: Float = 0
    for w in args {
        guard let id = index[w] else {
            info("詞庫沒有：\(w)")
            exit(1)
        }
        let bi = lm.logProb(prev, id), sk = lm.skip(prev2, id)
        let stored = lm.storedBigram(prev, id) != nil ? "有統計" : "退回"
        print(String(format: "%@\t雙連 %.2f（%@）\t隔詞 +%.2f", w, bi, stored, sk))
        total += bi + sk
        prev2 = prev
        prev = id
    }
    print(String(format: "合計 %.2f（未含讀音權重）", total))

case "keys":
    // 模擬按鍵，例如：keys --lm x.lm "5j/ jp6<down>2<enter>"
    // 特殊鍵：<space> <enter> <esc> <bs> <del> <left> <right> <up> <down> <home> <end>，大寫字母代表 Shift+字母
    // <pick:字> 在候選窗裡選指定的字（自動換頁）；<opt:,> 是 ⌥＋鍵、<shift:,> 是 Shift＋鍵（鍵寫沒按 Shift 時的字元）、
    // <num:1> 是數字鍵盤的鍵
    // 有給 --model 才用神經網路模型
    let refresh = try option("--model").map { try NeuralRunner.refresher(model: $0) }
    let context = option("--context") ?? ""
    let memoryPath = option("--memory")  // 指定記憶檔（會寫入，請用副本）
    let lm = loadModel()
    let session = InputSession(lm: lm, userModel: UserModel(lm: lm, fileURL: memoryPath.map { URL(fileURLWithPath: $0) }))
    session.precedingText = context
    let specials: [String: KeyEvent] = [
        "space": .space, "enter": .enter, "esc": .escape, "bs": .backspace, "del": .forwardDelete,
        "left": .left, "right": .right, "up": .up, "down": .down, "home": .home, "end": .end,
    ]
    var committed = ""
    func show(_ label: String) {
        var line = "\(label)\t組字：「\(session.markedText)」"
        if let list = session.candidateList {
            line += "\t候選：" + list.items.prefix(9).enumerated().map { i, c in
                (i == list.highlighted ? "▸" : "") + "\(i + 1).\(c.text)"
            }.joined(separator: " ")
        }
        print(line)
    }
    var chars = Array(args.joined(separator: " "))
    while !chars.isEmpty {
        let key: KeyEvent
        var label = String(chars[0])
        if chars[0] == "<", let close = chars.firstIndex(of: ">"),
           let prefix = ["opt:", "shift:", "num:"].first(where: {
               close == $0.count + 2 && String(chars[1..<close]).hasPrefix($0)
           }) {
            let c = chars[close - 1]
            switch prefix {
            case "opt:": key = .option(c)
            case "num:": key = .numpad(c)
            default: key = .character(c, shift: true)
            }
            label = String(chars[0...close])
            chars.removeFirst(close + 1)
        } else if chars[0] == "<", let close = chars.firstIndex(of: ">"), String(chars[1..<close]).hasPrefix("pick:") {
            let target = String(chars[6..<close])
            label = String(chars[0...close])
            chars.removeFirst(close + 1)
            guard let list = session.candidateList, let index = list.items.firstIndex(where: { $0.text == target }) else {
                show(label + "（候選窗裡沒有）")
                continue
            }
            while let current = session.candidateList, current.page != index / current.perPage { _ = session.handle(.pageDown) }
            key = .character(Character(String(index % list.perPage + 1)), shift: false)
        } else if chars[0] == "<", let close = chars.firstIndex(of: ">"), let k = specials[String(chars[1..<close])] {
            key = k
            label = String(chars[0...close])
            chars.removeFirst(close + 1)
        } else {
            let c = chars.removeFirst()
            key = c == " " ? .space : (c.isUppercase ? .character(Character(c.lowercased()), shift: true) : .character(c, shift: false))
        }
        let out = session.handle(key)
        refresh?(session)
        committed += out.commit
        if label.hasPrefix("<") || out.beep { show(label + (out.beep ? "（嗶）" : "")) }
    }
    show("結束")
    print("已送出：「\(committed)」")

case "reading":
    let lm = loadModel()
    let evaluator = Evaluator(lm: lm)
    if let path = option("--file") {
        let lines = try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: .newlines)
        print(evaluator.testItems(lines: lines)
            .map { "\($0.expected) | \($0.syllables.map(\.description).joined(separator: " "))" }.joined(separator: "\n"))
    }
    for text in args {
        let r = evaluator.reading(of: text)
        print(r.map { $0.map(\.description).joined(separator: " ") } ?? "（無法轉換）")
    }

case "eval":
    let limit = option("--limit").flatMap(Int.init) ?? .max
    let show = option("--show").flatMap(Int.init) ?? 30
    let timing = args.contains("--timing")
    args.removeAll { $0 == "--timing" }
    let lm = loadModel()
    guard let path = args.first else {
        print(usage)
        exit(1)
    }
    let lines = try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: .newlines)
    let evaluator = Evaluator(lm: lm)
    let start = Date()
    let r = evaluator.evaluate(lines: lines, limit: limit)
    for f in r.failures.prefix(show) {
        print("✗ 應為：\(f.expected)\n  結果：\(f.got)\n  注音：\(f.reading)")
    }
    print(String(format: "句子 %d 句，整句全對 %.1f%%，逐字正確率 %.2f%%（%.1f 秒）",
                 r.sentences, r.sentenceAccuracy * 100, r.charAccuracy * 100, Date().timeIntervalSince(start)))
    if timing, r.sentences > 0 {
        print(String(format: "其中整句選字 %.2f 秒（每句 %.3f 毫秒），其餘是中文轉注音與比對",
                     r.decodeSeconds, r.decodeSeconds * 1000 / Double(r.sentences)))
    }

case "nbest":
    // 每句列出前幾名整句與分數，給外部模型重新評分的實驗用。
    // 輸出：S<tab>應為<tab>decode 的結果，接著每個候選一行 C<tab>文字<tab>分數<tab>其中讀音比例的部分。
    // decode 的結果不在前幾名時補在最後。
    let count = option("--count").flatMap(Int.init) ?? 10
    let limit = option("--limit").flatMap(Int.init) ?? .max
    let lm = loadModel()
    guard let path = args.first else {
        print(usage)
        exit(1)
    }
    let lines = try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: .newlines)
    let evaluator = Evaluator(lm: lm)
    let decoder = evaluator.decoder
    var output = ""
    for (expected, syllables) in evaluator.testItems(lines: lines, limit: limit) {
        let tokens = syllables.map { Token.syllable($0) }
        let production = decoder.decode(tokens)
        let productionText = production.map(\.text).joined()
        var list = decoder.nbest(tokens, count: count)
        if !list.contains(where: { $0.text == productionText }) { list.append(decoder.pathScore(tokens, production)) }
        output += "S\t\(expected)\t\(productionText)\n"
        for c in list { output += "C\t\(c.text)\t\(c.score)\t\(c.readingWeight)\n" }
        if output.utf8.count > 1 << 20 {
            print(output, terminator: "")
            output = ""
        }
    }
    print(output, terminator: "")

case "merge":
    // 各種權重下的正確率。--seen：每行 0 或 1，1 表示這句出現在訓練資料裡（scripts/neural/overlap.py），另外列出其餘句子的正確率。
    // --context：每行是那一句前面的文字（可以是空的），給模型當前文。
    // --diff N：用第一個權重，列出原本對、合併後錯的 N 句，以及原本錯、合併後對的 N 句。
    let lm = loadModel()
    let weights = (option("--weights") ?? "\(CharacterScores.modelWeight)").split(separator: ",").compactMap { Float($0) }
    let limit = option("--limit").flatMap(Int.init) ?? .max
    let diff = option("--diff").flatMap(Int.init) ?? 0
    let seenPath = option("--seen")
    let scorePath = option("--scores"), modelPath = option("--model"), contextPath = option("--context")
    guard let path = args.first else {
        print(usage)
        exit(1)
    }
    let seen = try seenPath.map { try String(contentsOfFile: $0, encoding: .utf8).split(separator: "\n").map { $0 == "1" } }
    let evaluator = Evaluator(lm: lm)
    let items = evaluator.testItems(lines: try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: .newlines), limit: limit)
    let reference = try scorePath.map { try Evaluator.scoreFile($0, for: items) }
    var outputs = reference ?? []
    let contexts = try readContexts(contextPath, count: items.count)
    var inputs = items.map { ModelInput(tokens: $0.syllables.map { .syllable($0) }) }
    if reference == nil || modelPath != nil {
        inputs = zip(items, contexts).map { ModelInput(tokens: $0.syllables.map { .syllable($0) }, context: $1) }
        let start = Date()
        outputs = try NeuralRunner.predict(inputs, model: modelPath ?? defaultNeuralPath)
        info(String(format: "模型算 %d 句用了 %.1f 秒", items.count, Date().timeIntervalSince(start)))
        if let reference {
            let mine = zip(inputs, outputs).map { input, output in input.positions.map { output[$0] } }
            print("和 PyTorch 比較：" + NeuralRunner.compare(mine, reference))
        }
    }
    let scores: Evaluator.ScoreSource = { CharacterScores(outputs[$0], for: inputs[$0], weight: $1) }
    if let seen, limit == .max, seen.count != items.count {
        info("--seen 有 \(seen.count) 行，和 \(items.count) 句不符")
        exit(1)
    }
    func report(_ label: String, _ results: [String]) {
        var right = 0, chars = 0, rightChars = 0, freshRight = 0, fresh = 0
        for (i, (item, got)) in zip(items, results).enumerated() {
            let ok = Evaluator.isCorrect(item.expected, got)
            if ok { right += 1 }
            chars += item.expected.count
            rightChars += zip(item.expected, got).filter { Evaluator.equivalent($0, $1) }.count
            if let seen, !seen[i] {
                fresh += 1
                if ok { freshRight += 1 }
            }
        }
        var line = String(format: "%@\t整句 %.2f%%\t逐字 %.2f%%", label, 100 * Double(right) / Double(items.count),
                          100 * Double(rightChars) / Double(chars))
        if fresh > 0 { line += String(format: "\t沒出現在訓練資料的 %d 句：%.2f%%", fresh, 100 * Double(freshRight) / Double(fresh)) }
        print(line)
    }
    let baseline = evaluator.convert(items)
    report("現在的引擎", baseline)
    for (k, w) in weights.enumerated() {
        let results = evaluator.convert(items, weight: w, scores: scores)
        report("模型權重 \(w)", results)
        guard k == 0, diff > 0 else { continue }
        var broken: [Int] = [], fixed: [Int] = []
        for i in items.indices {
            let before = Evaluator.isCorrect(items[i].expected, baseline[i]), after = Evaluator.isCorrect(items[i].expected, results[i])
            if before, !after { broken.append(i) }
            if !before, after { fixed.append(i) }
        }
        print("修好 \(fixed.count) 句，弄壞 \(broken.count) 句")
        for (label, list) in [("弄壞", broken), ("修好", fixed)] {
            for i in list.enumerated().filter({ $0.offset % max(list.count / diff, 1) == 0 }).map(\.element).prefix(diff) {
                print("  \(label)｜應為 \(items[i].expected)｜原本 \(baseline[i])｜合併 \(results[i])")
            }
        }
    }

case "words":
    // 只打一個詞、換讀音、打成語，加模型前後對的比例（見 WordTest）。--context 同 merge。
    let lm = loadModel()
    let limit = option("--limit").flatMap(Int.init) ?? .max, show = option("--show").flatMap(Int.init) ?? 10
    let contextPath = option("--context"), modelPath = option("--model") ?? defaultNeuralPath
    guard let path = args.first else {
        print(usage)
        exit(1)
    }
    let evaluator = Evaluator(lm: lm)
    let items = evaluator.testItems(lines: try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: .newlines), limit: limit)
    try WordTest(evaluator: evaluator, model: modelPath, show: show).run(items, contexts: readContexts(contextPath, count: items.count))

case "simulate":
    // 照順序打完測試檔，選錯就改字再繼續，看選字記憶有沒有幫助。--context 同 merge。
    let lm = loadModel()
    let limit = option("--limit").flatMap(Int.init) ?? .max
    let contextPath = option("--context"), modelPath = option("--model") ?? defaultNeuralPath
    guard let path = args.first else {
        print(usage)
        exit(1)
    }
    let items = Evaluator(lm: lm).testItems(lines: try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: .newlines), limit: limit)
    let contexts = try readContexts(contextPath, count: items.count)
    let simulation = try MemorySimulation(lm: lm, items: items, contexts: contexts, model: modelPath)
    let settings = [("現在的引擎，沒有記憶", false, false), ("現在的引擎＋記憶", true, false),
                    ("加模型，沒有記憶", false, true), ("加模型＋記憶", true, true)]
    for ((label, _, _), r) in zip(settings, simulation.run(settings.map { (useMemory: $0.1, useModel: $0.2) })) {
        print(String(format: "%@\t不用改就全對 %.2f%%（錯 %d 句）\t改字 %d 次\t清單裡找不到 %d 句", label,
                     100 * Double(r.exact) / Double(r.sentences), r.sentences - r.exact, r.picks, r.stuck))
    }

case "typing":
    let plain = args.contains("--no-model")
    args.removeAll { $0 == "--no-model" }
    let lm = loadModel()
    let limit = option("--limit").flatMap(Int.init) ?? 25, gap = option("--gap").flatMap(Double.init) ?? 0.1
    let contextPath = option("--context"), modelPath = option("--model") ?? defaultNeuralPath
    guard let path = args.first else {
        print(usage)
        exit(1)
    }
    let items = Evaluator(lm: lm).testItems(lines: try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: .newlines), limit: limit)
    let contexts = try readContexts(contextPath, count: items.count)
    let model = plain ? nil : LiveModel(url: URL(fileURLWithPath: modelPath))
    let start = Date()
    while model?.status == .loading { usleep(1000) }
    if let model {
        guard model.status == .ready else {
            info("無法載入 \(modelPath)")
            exit(1)
        }
        print(String(format: "載入模型用了 %.0f 毫秒", Date().timeIntervalSince(start) * 1000))
    }
    TypingBenchmark.run(lm: lm, items: items, contexts: contexts, model: model, gap: gap)

case "training-data":
    // 語料轉成注音與國字的對照，格式見 TrainingDump。語料檔的順序要和建模型時相同，保留句才會相同。
    let heldout = args.contains("--heldout")
    args.removeAll { $0 == "--heldout" }
    let lm = loadModel()
    guard let out = option("--out"), let weights = option("--weights"), !args.isEmpty else {
        print(usage)
        exit(1)
    }
    let curated = try String(contentsOfFile: weights, encoding: .utf8).split(whereSeparator: \.isNewline)
        .filter { !$0.hasPrefix("#") }.compactMap { $0.split(separator: " ").first.map(String.init) }
    try writeTrainingData(lm: lm, curated: Set(curated), files: args, directory: URL(fileURLWithPath: out), heldout: heldout)

case "tis":
    // 系統輸入方式裡的棒棒注音（含改名前的 BunbunZhuyin），以及目前選用的輸入法。只讀不改。
    func property(_ source: TISInputSource, _ key: CFString) -> Any? {
        guard let p = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(p).takeUnretainedValue()
    }
    let sources = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource] ?? []
    var found = false
    for source in sources {
        guard let id = property(source, kTISPropertyInputSourceID) as? String,
              id.hasPrefix("com.ychsiao.inputmethod.") else { continue }
        found = true
        let enabled = (property(source, kTISPropertyInputSourceIsEnabled) as? Bool) == true
        let selected = (property(source, kTISPropertyInputSourceIsSelected) as? Bool) == true
        print("\(id)\t名稱：\(property(source, kTISPropertyLocalizedName) as? String ?? "-")\t已啟用：\(enabled ? "是" : "否")\t使用中：\(selected ? "是" : "否")")
    }
    if !found { print("系統輸入方式裡沒有棒棒注音") }
    let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
    print("目前的輸入法：\(property(current, kTISPropertyLocalizedName) as? String ?? "-")（\(property(current, kTISPropertyInputSourceID) as? String ?? "-")）")

case "register":
    guard let path = args.first else {
        print(usage)
        exit(1)
    }
    let status = TISRegisterInputSource(URL(fileURLWithPath: path) as CFURL)
    if status == noErr {
        print("已向系統註冊：\(path)")
    } else {
        info("註冊失敗，錯誤碼 \(status)")
        exit(1)
    }

default:
    print(usage)
    exit(1)
}
