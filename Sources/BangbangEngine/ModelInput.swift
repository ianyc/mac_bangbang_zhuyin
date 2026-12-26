import Foundation

/// 交給神經網路模型的一段：前文（已經送出的字）＋組字區。每格是已知的字元，或一個要選字的音節。
/// 編碼方式和訓練資料相同（見 bangbang-tool 的 TrainingDump），兩邊要一起改。
public struct ModelInput: Hashable {
    public enum Cell: Hashable {
        /// 字元碼，見 ModelInput.code。
        case character(UInt16)
        /// 音節代碼（Syllable.code）。
        case syllable(UInt16)
    }

    /// 前文最多幾格。
    public static let contextLimit = 16

    public let cells: [Cell]
    /// 組字區的每一格在 cells 裡的位置。連續的數字、英文會併成一格，所以不是一對一。
    public let positions: [Int]

    /// context：組字區前面的文字，只看最後一行。pins：使用者選定的詞，當成已知的字。
    public init(tokens: [Token], pins: [Pin] = [], context: String = "", words: WordTable? = nil) {
        var cells = ModelInput.contextCells(context)
        var known: [Int: UInt16] = [:]
        if let words {
            for pin in pins {
                var i = pin.start
                words.forEachScalar(Int(pin.word)) { scalar in
                    known[i] = ModelInput.code(scalar)
                    i += 1
                }
            }
        }
        var positions: [Int] = []
        let start = cells.count
        for (i, token) in tokens.enumerated() {
            switch token {
            case .syllable(let s):
                cells.append(known[i].map { .character($0) } ?? .syllable(s.code))
            case .literal(let text):
                let code = text.unicodeScalars.first.map { ModelInput.code($0.value) } ?? 0xFFFD
                if !(cells.count > start && ModelInput.merges(code, into: cells.last)) { cells.append(.character(code)) }
            }
            positions.append(cells.count - 1)
        }
        self.cells = cells
        self.positions = positions
    }

    /// 前文的最後幾格。只看最後一行：訓練時的前文不跨過換行。
    static func contextCells(_ text: String) -> [Cell] {
        var cells: [Cell] = []
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace, CharacterSet.newlines.contains(scalar) {
                cells.removeAll()
                continue
            }
            // 其他控制字元（例如 Tab）在訓練資料裡直接略過。
            if scalar.value < 0x20 { continue }
            let code = ModelInput.code(scalar.value)
            if !merges(code, into: cells.last) { cells.append(.character(code)) }
        }
        return Array(cells.suffix(contextLimit))
    }

    /// 數字都是 1、英文字母都是 2、空白都是半形空白，其他是字元本身。
    static func code(_ c: UInt32) -> UInt16 {
        switch c {
        case 0x30...0x39, 0xFF10...0xFF19: return 1
        case 0x41...0x5A, 0x61...0x7A, 0xFF21...0xFF3A, 0xFF41...0xFF5A: return 2
        case 0x20, 0x3000, 0xA0: return 0x20
        default: return c < 0x10000 ? UInt16(c) : 0xFFFD
        }
    }

    /// 連續的數字、英文或相同的符號併成一格；國字不併（哈哈）。
    private static func merges(_ code: UInt16, into last: Cell?) -> Bool {
        guard last == .character(code) else { return false }
        switch code {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF: return false
        default: return true
        }
    }
}

/// 模型的輸出：cells 每一格最可能的幾個字與對數機率（高的在前）；已知的字元是空的。
public typealias ModelOutput = [[(scalar: UInt32, logProb: Float)]]
