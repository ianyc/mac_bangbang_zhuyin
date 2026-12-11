import BangbangEngine
import Carbon
import Foundation

let usage = """
用法：
  bangbang-tool build-lm --data <小麥資料夾> --weights <讀音比例檔> [--discouraged <少用字檔>] [--extra <補充讀音檔>]
                         --out <模型檔> [--heldout <檔案>] [--reading-report <檔案>] [--min-bigram N] [語料檔...]
  bangbang-tool convert [--lm <模型檔>] <注音，音節以空白分隔>
  bangbang-tool lookup  [--lm <模型檔>] <注音>
  bangbang-tool score   [--lm <模型檔>] <詞> <詞> ...
  bangbang-tool reading [--lm <模型檔>] <中文> ...
  bangbang-tool eval    [--lm <模型檔>] <測試句檔> [--limit N] [--show N] [--timing]
  bangbang-tool keys    [--lm <模型檔>] [--memory <記憶檔>] "<按鍵>"
  bangbang-tool tis     列出系統輸入方式裡的棒棒注音（是否註冊、啟用、選用）
  bangbang-tool register <輸入法 .app 路徑>
沒有指定 --lm 時，使用 repo 的 build/bangbang-v3.lm。
"""

/// 沒有指定 --lm 時用的模型檔：從這個原始檔的位置推算 repo 根目錄（同 Windows 版編譯時寫入的路徑）。
let defaultModelPath = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("build/bangbang-v3.lm").path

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
    let memoryPath = option("--memory")  // 指定記憶檔（會寫入，請用副本）
    let lm = loadModel()
    let session = InputSession(lm: lm, userModel: UserModel(lm: lm, fileURL: memoryPath.map { URL(fileURLWithPath: $0) }))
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
        committed += out.commit
        if label.hasPrefix("<") || out.beep { show(label + (out.beep ? "（嗶）" : "")) }
    }
    show("結束")
    print("已送出：「\(committed)」")

case "reading":
    let lm = loadModel()
    let evaluator = Evaluator(lm: lm)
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
