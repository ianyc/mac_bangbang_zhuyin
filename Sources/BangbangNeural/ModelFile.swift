#if arch(arm64)
import Foundation

/// 神經網路模型檔（scripts/neural/export.py 產生，兩邊要一起改）。
///
/// 用 mmap 對應、不複製：權重是可隨時釋放的檔案快取，GPU 也直接讀同一塊記憶體。
/// 檔頭是 12 個 UInt32：magic、版本、字數、第一個可輸出的字、音節數、向量長度、層數、注意力頭數、中間層長度、
/// 最多幾格、候選字總數、檔案佔幾個分頁。接著各個表格依序排列，每個都從分頁（16 KB）開頭開始。
public final class ModelFile {
    static let magic: UInt32 = 0x4E4E_4242  // "BBNN"
    static let version: UInt32 = 1
    static let page = 16384

    public enum FileError: Error { case cannotOpen, badFormat, truncated }

    /// 給 GPU 用的權重（半精度）。byteCount 補到分頁大小。
    struct Weight {
        let pointer: UnsafeMutableRawPointer
        let byteCount: Int
        let shape: [Int]
    }

    struct Config {
        let chars, firstOutput, syllables, hidden, layers, heads, ff, positions: Int
    }

    let config: Config
    /// 字元碼（TrainingDump 的編碼）→ 字的編號。
    let charID: UnsafeBufferPointer<UInt16>
    /// 字的編號 → Unicode 碼；特殊記號是 0。
    let scalars: UnsafeBufferPointer<UInt32>
    /// 音節代碼，由小到大；第 i 個的音節編號是 i + 1。
    let syllableCodes: UnsafeBufferPointer<UInt16>
    /// 音節編號 s 的候選字是 candidates[candidateStart[s] ..< candidateStart[s + 1]]。
    let candidateStart: UnsafeBufferPointer<UInt32>
    let candidates: UnsafeBufferPointer<UInt32>
    let bias: UnsafeBufferPointer<Float>
    /// 字（0 ..< 字數）與音節（字數 + 音節編號）的向量。
    let embedding: UnsafeBufferPointer<Float16>
    let position: UnsafeBufferPointer<Float>
    /// 依計算的順序排列，見 NeuralModel.buildGraph。
    let weights: [Weight]

    private let base: UnsafeMutableRawPointer
    private let size: Int

    public init(url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw FileError.cannotOpen }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= ModelFile.page else { throw FileError.cannotOpen }
        let size = Int(info.st_size)
        guard let base = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), base != MAP_FAILED else { throw FileError.cannotOpen }
        var offset = 0
        func next<T>(_ count: Int) throws -> UnsafeBufferPointer<T> {
            let bytes = count * MemoryLayout<T>.stride
            guard count >= 0, offset + bytes <= size else { throw FileError.truncated }
            let pointer = (base + offset).bindMemory(to: T.self, capacity: count)
            offset += (bytes + ModelFile.page - 1) / ModelFile.page * ModelFile.page
            return UnsafeBufferPointer(start: pointer, count: count)
        }
        func weight(_ shape: [Int]) throws -> Weight {
            let start = offset
            let _: UnsafeBufferPointer<Float16> = try next(shape.reduce(1, *))
            return Weight(pointer: base + start, byteCount: offset - start, shape: shape)
        }
        do {
            let h: UnsafeBufferPointer<UInt32> = try next(12)
            guard h[0] == ModelFile.magic, h[1] == ModelFile.version else { throw FileError.badFormat }
            guard Int(h[11]) * ModelFile.page == size else { throw FileError.truncated }
            let c = Config(chars: Int(h[2]), firstOutput: Int(h[3]), syllables: Int(h[4]), hidden: Int(h[5]), layers: Int(h[6]),
                           heads: Int(h[7]), ff: Int(h[8]), positions: Int(h[9]))
            config = c
            charID = try next(65536)
            scalars = try next(c.chars)
            syllableCodes = try next(c.syllables)
            candidateStart = try next(c.syllables + 2)
            candidates = try next(Int(h[10]))
            bias = try next(c.chars)
            embedding = try next((c.chars + c.syllables + 1) * c.hidden)
            position = try next(c.positions * c.hidden)
            let d = c.hidden
            var weights = [try weight([d]), try weight([d])]
            for _ in 0..<c.layers {
                for shape in [[d, 3 * d], [3 * d], [d, d], [d], [d], [d], [d, c.ff], [c.ff], [c.ff, d], [d], [d], [d]] {
                    weights.append(try weight(shape))
                }
            }
            for shape in [[d, d], [d], [d], [d]] { weights.append(try weight(shape)) }
            guard offset == size else { throw FileError.badFormat }
            self.weights = weights
        } catch {
            munmap(base, size)
            throw error
        }
        self.base = base
        self.size = size
    }

    deinit { munmap(base, size) }

    /// 音節代碼 → 音節編號；沒有這個音節時是 0。
    func syllableID(_ code: UInt16) -> Int {
        var lo = 0, hi = syllableCodes.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if syllableCodes[mid] < code { lo = mid + 1 } else { hi = mid }
        }
        return lo < syllableCodes.count && syllableCodes[lo] == code ? lo + 1 : 0
    }
}
#endif
