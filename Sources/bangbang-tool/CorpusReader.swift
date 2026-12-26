import Foundation

/// 逐篇讀語料檔：每篇文章是 JSON 裡的一個 "text" 字串。建模型與產生訓練資料共用。
struct CorpusReader {
    private let data: Data
    private let stripPTTHeader: Bool
    private static let marker = Array("\"text\": \"".utf8)
    private static let pttBody = Array("\n內文: ".unicodeScalars.map(\.value))

    init(file url: URL, stripPTTHeader: Bool) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        self.stripPTTHeader = stripPTTHeader
    }

    /// 依序對每篇文章呼叫 body：文章的字元碼，以及內文開始的位置（PTT 的文章跳過作者、標題等標頭）。
    func forEachDocument(_ body: (_ scalars: [UInt32], _ start: Int) -> Void) {
        var scalars: [UInt32] = []
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var i = 0
            while let quote = CorpusReader.nextDocument(bytes, from: i) {
                i = CorpusReader.decodeJSONString(bytes, from: quote, into: &scalars)
                body(scalars, bodyStart(scalars))
            }
        }
    }

    /// 每篇文章的字串開始的位置（左引號）。用來把文章分給多個執行緒。
    func documentOffsets() -> [Int] {
        var offsets: [Int] = []
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var i = 0
            while let quote = CorpusReader.nextDocument(bytes, from: i) {
                offsets.append(quote)
                i = quote + 1
            }
        }
        return offsets
    }

    /// 讀出 documentOffsets 裡的一篇，結果放在 scalars；回傳內文開始的位置。
    func readDocument(at quote: Int, into scalars: inout [UInt32]) -> Int {
        data.withUnsafeBytes { raw in
            _ = CorpusReader.decodeJSONString(raw.bindMemory(to: UInt8.self), from: quote, into: &scalars)
        }
        return bodyStart(scalars)
    }

    private func bodyStart(_ scalars: [UInt32]) -> Int {
        guard stripPTTHeader, let pos = CorpusReader.find(CorpusReader.pttBody, in: scalars) else { return 0 }
        return pos + CorpusReader.pttBody.count
    }

    /// 找下一個 "text": "，回傳字串左引號的位置。
    private static func nextDocument(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        var i = start
        let n = bytes.count
        while i + marker.count < n {
            if bytes[i] == UInt8(ascii: "\""), matches(bytes, at: i, marker) { return i + marker.count - 1 }
            i += 1
        }
        return nil
    }

    private static func matches(_ bytes: UnsafeBufferPointer<UInt8>, at i: Int, _ pattern: [UInt8]) -> Bool {
        for k in 0..<pattern.count where bytes[i + k] != pattern[k] { return false }
        return true
    }

    private static func find(_ pattern: [UInt32], in text: [UInt32]) -> Int? {
        guard text.count >= pattern.count else { return nil }
        outer: for i in 0...(text.count - pattern.count) {
            for k in 0..<pattern.count where text[i + k] != pattern[k] { continue outer }
            return i
        }
        return nil
    }

    /// 解析從 quote 位置開始的 JSON 字串，結果放在 scalars；回傳字串結束後的位置。
    private static func decodeJSONString(_ b: UnsafeBufferPointer<UInt8>, from quote: Int, into scalars: inout [UInt32]) -> Int {
        scalars.removeAll(keepingCapacity: true)
        var i = quote + 1
        let n = b.count
        func hex4(_ at: Int) -> UInt32? {
            guard at + 4 <= n else { return nil }
            var v: UInt32 = 0
            for k in 0..<4 {
                let c = b[at + k]
                let d: UInt32
                switch c {
                case 48...57: d = UInt32(c - 48)
                case 65...70: d = UInt32(c - 55)
                case 97...102: d = UInt32(c - 87)
                default: return nil
                }
                v = v << 4 | d
            }
            return v
        }
        while i < n {
            let c = b[i]
            if c == UInt8(ascii: "\"") { return i + 1 }
            if c == UInt8(ascii: "\\"), i + 1 < n {
                let e = b[i + 1]
                i += 2
                switch e {
                case UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"): scalars.append(10)
                case UInt8(ascii: "u"):
                    guard var v = hex4(i) else { continue }
                    i += 4
                    if (0xD800..<0xDC00).contains(v), i + 6 <= n, b[i] == UInt8(ascii: "\\"), b[i + 1] == UInt8(ascii: "u"),
                       let low = hex4(i + 2), (0xDC00..<0xE000).contains(low) {
                        v = 0x10000 + ((v - 0xD800) << 10) + (low - 0xDC00)
                        i += 6
                    }
                    scalars.append(v)
                default: scalars.append(UInt32(e))
                }
                continue
            }
            // UTF-8 解碼
            if c < 0x80 {
                scalars.append(UInt32(c))
                i += 1
            } else if c < 0xE0, i + 1 < n {
                scalars.append(UInt32(c & 0x1F) << 6 | UInt32(b[i + 1] & 0x3F))
                i += 2
            } else if c < 0xF0, i + 2 < n {
                scalars.append(UInt32(c & 0x0F) << 12 | UInt32(b[i + 1] & 0x3F) << 6 | UInt32(b[i + 2] & 0x3F))
                i += 3
            } else if i + 3 < n {
                scalars.append(UInt32(c & 0x07) << 18 | UInt32(b[i + 1] & 0x3F) << 12 | UInt32(b[i + 2] & 0x3F) << 6 | UInt32(b[i + 3] & 0x3F))
                i += 4
            } else {
                i += 1
            }
        }
        return n
    }
}
