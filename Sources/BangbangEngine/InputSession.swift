import Foundation

/// 與鍵盤配置無關的按鍵事件。字元一律是美式鍵盤上「沒按 Shift」時的字元（字母為小寫）。
public enum KeyEvent: Equatable {
    case character(Character, shift: Bool)
    /// 按著 Option（⌥，沒有其他修飾鍵）的按鍵：⌥＋標點打全形標點，見 Punctuation.option。
    case option(Character)
    case numpad(Character)
    case space
    case enter
    case backspace
    case forwardDelete
    case escape
    case tab
    case left, right, up, down
    case home, end, pageUp, pageDown
}

/// 一次按鍵處理的結果，由輸入法外殼套用到目前的 App。
public struct SessionOutput: Equatable {
    /// false 表示這個按鍵交還給 App 處理。
    public var handled: Bool
    /// 要直接送出到 App 的文字。
    public var commit: String = ""
    public var beep = false

    static let passThrough = SessionOutput(handled: false)
    static let consumed = SessionOutput(handled: true)
    static let rejected = SessionOutput(handled: true, beep: true)
}

/// 候選字視窗的狀態。
public struct CandidateList: Equatable {
    public let items: [Candidate]
    public var highlighted: Int = 0
    public let perPage: Int

    public var page: Int { highlighted / perPage }
    public var pageCount: Int { max(1, (items.count + perPage - 1) / perPage) }
    public var pageRange: Range<Int> {
        let start = page * perPage
        return start..<min(items.count, start + perPage)
    }
    public var highlightedInPage: Int { highlighted - page * perPage }
}

/// 注音模式下的按鍵狀態機：拼注音、整句選字、游標、候選字、標點符號。
public final class InputSession {
    public let composition: Composition
    public let userModel: UserModel?
    public private(set) var composer = BopomofoComposer()
    public private(set) var candidateList: CandidateList?
    /// 組字區前面、文件裡已經有的文字，給神經網路模型當前文（最後幾個字就夠）。
    /// 這裡只記得自己剛送出的字；外殼讀得到文件內容時，在開始組字時換成真正的內容。
    public var precedingText = ""
    /// 模型的分數是照組字區的哪一版算的（Composition.revision）。
    private var appliedRevision: Int?
    /// 組字區超過這個長度，就自動送出最前面的詞。
    /// 30 格比照 Windows 版（2026-11-26 使用者要求，原本是 20 格）。
    public var maxCompositionLength = 30
    public var candidatesPerPage = 9

    public init(lm: LanguageModel, userModel: UserModel? = nil) {
        self.userModel = userModel
        self.composition = Composition(decoder: Decoder(lm: lm, adjuster: userModel))
    }

    var lm: LanguageModel { composition.decoder.lm }

    public var isComposing: Bool { !composer.isEmpty || !composition.isEmpty }

    /// 要顯示在 App 裡、帶底線的組字文字。
    public var markedText: String {
        composition.textBeforeCursor + composer.display + composition.textAfterCursor
    }

    /// 組字文字中游標的位置（以字元計）。
    public var markedCursor: Int { composition.cursor + composer.display.count }

    /// 候選字對應的組字範圍（以字元計），用來標示正在選哪幾個字。
    public var candidateRange: Range<Int>? {
        guard let list = candidateList else { return nil }
        let item = list.items[list.highlighted]
        return item.start..<(item.start + item.length)
    }

    /// 要交給神經網路模型算的內容。不用算時是 nil：沒有要選的字、已經算過，
    /// 或只有一個音、前面也沒有字（沒有線索，只看字頻，見 leadingContext）。
    public var modelInput: ModelInput? {
        guard !composition.isEmpty, composition.revision != appliedRevision else { return nil }
        let input = ModelInput(tokens: composition.tokens, pins: composition.pins, context: precedingText, words: lm.words)
        let asks = input.cells.contains { if case .syllable = $0 { return true } else { return false } }
        return asks && input.cells.count > 1 ? input : nil
    }

    /// 套用模型的結果，重新選字。組字區已經變了，或正在選候選字時不套用，回傳 false。
    @discardableResult
    public func apply(_ output: ModelOutput, for input: ModelInput) -> Bool {
        guard candidateList == nil, input == modelInput else { return false }
        composition.apply(CharacterScores(output, for: input))
        appliedRevision = composition.revision
        return true
    }

    /// 送出所有組字（切換 App、切換輸入法時用）。
    public func commitAll() -> String {
        let text = composition.text
        reset()
        return text
    }

    public func reset() {
        clearComposition()
        precedingText = ""
    }

    private func clearComposition() {
        composer.clear()
        composition.clear()
        candidateList = nil
    }

    public func handle(_ key: KeyEvent) -> SessionOutput {
        let output = process(key)
        if output.handled {
            precedingText = String((precedingText + output.commit).suffix(2 * ModelInput.contextLimit))
        } else {
            // 交給 App 的按鍵（方向鍵、換行、刪除…）會移動游標或改內容，不知道前面是什麼了。
            precedingText = ""
        }
        return output
    }

    private func process(_ key: KeyEvent) -> SessionOutput {
        // 開始組字前，確認選字記憶檔沒被換掉（例如從另一台電腦複製過來）或刪掉。
        if !isComposing { userModel?.refresh() }
        if candidateList != nil {
            if let out = handleCandidateKey(key) { return out }
            candidateList = nil
        }
        switch key {
        case .character(let c, let shift):
            return handleCharacter(c, shift: shift)
        case .option(let c):
            // ⌥＋標點：全形標點，和其他全形標點一樣進組字區，按 ↓ 可以換。
            if let p = Punctuation.option[c] { return insertLiteral(p) }
            return .passThrough
        case .numpad(let c):
            return insertLiteral(String(c))
        case .space:
            if !composer.isEmpty { return completeSyllable(tone: 1) }
            // 組字中按空白：在組字區放一個半形空白，按 Enter 才送出。
            if !composition.isEmpty { return insertLiteral(" ") }
            return .passThrough
        case .enter:
            guard isComposing else { return .passThrough }
            let text = composition.text
            clearComposition()
            return SessionOutput(handled: true, commit: text)
        case .backspace:
            if !composer.isEmpty {
                composer.backspace()
                return .consumed
            }
            guard !composition.isEmpty else { return .passThrough }
            return composition.deleteBackward() ? .consumed : .rejected
        case .forwardDelete:
            guard isComposing else { return .passThrough }
            guard composer.isEmpty else { return .rejected }
            return composition.deleteForward() ? .consumed : .rejected
        case .escape:
            if !composer.isEmpty {
                composer.clear()
                return .consumed
            }
            guard !composition.isEmpty else { return .passThrough }
            clearComposition()
            return .consumed
        case .left, .right, .home, .end:
            guard isComposing else { return .passThrough }
            guard composer.isEmpty else { return .rejected }
            let target: Int
            switch key {
            case .left: target = composition.cursor - 1
            case .right: target = composition.cursor + 1
            case .home: target = 0
            default: target = composition.count
            }
            return composition.moveCursor(to: target) ? .consumed : .rejected
        case .down:
            guard isComposing else { return .passThrough }
            guard composer.isEmpty else { return .rejected }
            return openCandidates() ? .consumed : .rejected
        case .up, .tab, .pageUp, .pageDown:
            return isComposing ? .consumed : .passThrough
        }
    }

    // MARK: - 一般按鍵

    private func handleCharacter(_ c: Character, shift: Bool) -> SessionOutput {
        if shift {
            // Shift + 字母：半形大寫英文。
            if c.isLetter, c.isASCII { return insertLiteral(c.uppercased()) }
            if let p = Punctuation.shifted[c] { return insertLiteral(p) }
            return isComposing ? .consumed : .passThrough
        }
        if let component = DaChenLayout.component(for: c) {
            if case .tone(let t) = component {
                // 沒有注音時按聲調鍵：不做事。
                return composer.isEmpty ? (isComposing ? .rejected : .consumed) : completeSyllable(tone: t)
            }
            composer.receive(component)
            return .consumed
        }
        if let p = Punctuation.unshifted[c] { return insertLiteral(p) }
        return isComposing ? .consumed : .passThrough
    }

    private func completeSyllable(tone: UInt8) -> SessionOutput {
        guard var s = composer.completed(tone: tone) else { return .rejected }
        if !lm.hasReading(s) {
            // ㄐㄑㄒ 後面打成 ㄨ 時，自動改成 ㄩ。
            if [12, 13, 14].contains(s.consonant), s.medial == 2 {
                var fixed = s
                fixed.medial = 3
                if lm.hasReading(fixed) { s = fixed }
            }
            guard lm.hasReading(s) else { return .rejected }
        }
        composer.clear()
        composition.insert(.syllable(s))
        return SessionOutput(handled: true, commit: composition.commitLeading(keeping: maxCompositionLength))
    }

    /// 英文字母、標點：組字中一律放進組字區。沒有組字時，全形標點也進入組字區（按 Enter 才送出，
    /// 同微軟新注音）；半形英數符號則直接送出。
    private func insertLiteral(_ text: String) -> SessionOutput {
        composer.clear()
        if composition.isEmpty, text.allSatisfy(\.isASCII) { return SessionOutput(handled: true, commit: text) }
        composition.insert(.literal(text))
        return SessionOutput(handled: true, commit: composition.commitLeading(keeping: maxCompositionLength))
    }

    // MARK: - 候選字

    private func openCandidates() -> Bool {
        var items = composition.candidates()
        guard !items.isEmpty else { return false }
        // 目前顯示的詞排第一筆（同微軟新注音）；它是更長詞的一部分時，把目前顯示的那個字排第一。
        let position = items[0].start
        let shown = Array(composition.text)
        if let node = composition.walk.first(where: { $0.start <= position && position < $0.end }) {
            let current = items.firstIndex { $0.start == node.start && $0.length == node.length && $0.word == node.word }
                ?? (position < shown.count ? items.firstIndex { $0.length == 1 && $0.text == String(shown[position]) } : nil)
            if let current { items.insert(items.remove(at: current), at: 0) }
        }
        candidateList = CandidateList(items: items, perPage: candidatesPerPage)
        return true
    }

    /// 回傳 nil 表示關閉候選窗，並把這個按鍵當一般按鍵處理。
    private func handleCandidateKey(_ key: KeyEvent) -> SessionOutput? {
        guard var list = candidateList else { return nil }
        switch key {
        case .character(let c, false) where ("1"..."9").contains(c):
            let index = list.page * list.perPage + Int(String(c))! - 1
            guard index < list.items.count, index < (list.page + 1) * list.perPage else { return .rejected }
            choose(list.items[index])
            return .consumed
        case .enter:
            choose(list.items[list.highlighted])
            return .consumed
        case .down:
            guard list.highlighted + 1 < list.items.count else { return .rejected }
            list.highlighted += 1
        case .up:
            guard list.highlighted > 0 else { return .rejected }
            list.highlighted -= 1
        case .space, .right, .pageDown:
            let next = (list.page + 1) * list.perPage
            list.highlighted = next < list.items.count ? next : 0
        case .left, .pageUp:
            let prev = list.page - 1
            list.highlighted = (prev >= 0 ? prev : list.pageCount - 1) * list.perPage
        case .escape, .backspace:
            candidateList = nil
            return .consumed
        default:
            return nil
        }
        candidateList = list
        return .consumed
    }

    private func choose(_ candidate: Candidate) {
        let wasAtEnd = composition.cursor == composition.count
        let gap = composition.modelGap(candidate)
        composition.select(candidate)
        if let word = candidate.word {
            let key = ReadingKey(composition.tokens[candidate.start..<(candidate.start + candidate.length)].compactMap { $0.syllable?.code })
            userModel?.learn(prev: composition.wordEnding(at: candidate.start), word: word, key: key, modelGap: gap)
        }
        // 選完後游標移到這個詞後面，方便繼續往後修正。
        if !wasAtEnd { composition.moveCursor(to: candidate.start + candidate.length) }
        candidateList = nil
    }
}

/// 成對的括號。
public enum Brackets {
    static let pairs: [(String, String)] = [
        ("「", "」"), ("『", "』"), ("（", "）"), ("〈", "〉"), ("《", "》"), ("【", "】"), ("〔", "〕"),
        ("［", "］"), ("｛", "｝"), ("“", "”"), ("‘", "’"), ("(", ")"), ("[", "]"), ("{", "}"),
    ]
    static let closing = Dictionary(uniqueKeysWithValues: pairs.map { ($0.0, $0.1) })
    static let opening = Dictionary(uniqueKeysWithValues: pairs.map { ($0.1, $0.0) })

    /// 把括號 old 換成 new 時，配對的另一半應該換成什麼；new 不是同一邊的括號時回傳 nil。
    static func counterpart(replacing old: String, with new: String) -> String? {
        if closing[old] != nil { return closing[new] }
        if opening[old] != nil { return opening[new] }
        return nil
    }
}

/// 標點符號，比照 Windows 11 的微軟注音（2026-11-26 起，和 Windows 版相同，只是 Windows 的 Ctrl 換成 ⌥）：
/// Shift＋標點與 ' [ ] 是半形；全形標點用 ⌥＋, . ; ' [ ]。
public enum Punctuation {
    public static let unshifted: [Character: String] = [
        "'": "'", "[": "[", "]": "]", "`": "`", "=": "=", "\\": "\\",
    ]

    /// 和美式鍵盤按 Shift 打出的半形符號相同；只有 Shift＋[ ] 仍是全形的『』。
    public static let shifted: [Character: String] = [
        ",": "<", ".": ">", "/": "?", ";": ":", "'": "\"",
        "1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*",
        "9": "(", "0": ")", "-": "_", "=": "+",
        "[": "『", "]": "』", "\\": "|", "`": "~",
    ]

    /// ⌥＋標點：全形標點。
    public static let option: [Character: String] = [
        ",": "，", ".": "。", ";": "；", "'": "、", "[": "【", "]": "】",
    ]

    /// 符號候選：同一組裡是該符號的全形／半形，以及同一個鍵上的另一個符號（含全形／半形）。
    /// 例如「：」的鍵上還有「；」，所以候選是 ：:；;。每個符號都必須是單一字元。
    /// 「，」的第二個候選是「、」；「【」之後是「「」「『」，「】」同理（使用者指定）。
    static let groups: [[String]] = [
        ["，", "、", ",", "＜", "<", "〈", "《"],
        ["。", ".", "．", "＞", ">", "〉", "》"],
        ["？", "?", "／", "/"],
        ["：", ":", "；", ";"],
        ["、", "'", "；", "＂", "\"", "“", "”", "‘", "’"],
        ["！", "!", "１", "1"],
        ["@", "＠", "２", "2"],
        ["#", "＃", "３", "3"],
        ["$", "＄", "４", "4"],
        ["%", "％", "５", "5"],
        ["^", "＾", "︿", "６", "6"],
        ["&", "＆", "７", "7"],
        ["*", "＊", "８", "8"],
        ["（", "(", "９", "9"],
        ["）", ")", "０", "0"],
        ["_", "＿", "-", "－", "—"],
        ["+", "＋", "=", "＝"],
        ["【", "「", "『", "[", "{", "［", "｛", "〔"],
        ["】", "」", "』", "]", "}", "］", "｝", "〕"],
        ["～", "~", "`", "‵"],
        ["\\", "＼", "|", "｜"],
        [" ", "\u{3000}"],
    ]

    /// 某個符號的候選清單：自己排第一，其餘照組內順序。優先用「以它開頭」的那一組
    /// （例如「、」也出現在「，」那一組，但它有自己的一組），沒有的話用第一個含有它的組。
    /// 不在任何一組時回傳空陣列。
    public static func alternatives(for symbol: String) -> [String] {
        guard let group = groups.first(where: { $0.first == symbol }) ?? groups.first(where: { $0.contains(symbol) })
        else { return [] }
        return [symbol] + group.filter { $0 != symbol }
    }
}
