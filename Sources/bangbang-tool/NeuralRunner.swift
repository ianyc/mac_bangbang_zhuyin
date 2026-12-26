import BangbangEngine
import BangbangNeural
import Foundation

/// 用輸入法裡同一套 GPU 推論跑整個測試檔。
enum NeuralRunner {
    struct Unavailable: Error {}

    /// 每一段的模型輸出，順序和 inputs 相同。一次算 batch 段，長度相近的放在一起。
    static func predict(_ inputs: [ModelInput], model path: String, batch: Int = 64) throws -> [ModelOutput] {
        #if arch(arm64)
        let model = try NeuralModel(file: ModelFile(url: URL(fileURLWithPath: path)), batch: batch)
        var outputs = [ModelOutput](repeating: [], count: inputs.count)
        let order = inputs.indices.sorted { (inputs[$0].cells.count, $0) < (inputs[$1].cells.count, $1) }
        for first in stride(from: 0, to: order.count, by: batch) {
            let part = order[first..<min(first + batch, order.count)]
            guard let result = model.predict(part.map { inputs[$0] }) else { throw Unavailable() }
            for (i, output) in zip(part, result) { outputs[i] = output }
        }
        return outputs
        #else
        throw Unavailable()
        #endif
    }

    /// 讓模型算組字區並套用，每次都等它算完（輸入法用的是 LiveModel，最多只等一小段時間）。
    static func refresher(model path: String) throws -> (InputSession) -> Void {
        #if arch(arm64)
        let model = try NeuralModel(file: ModelFile(url: URL(fileURLWithPath: path)))
        return { session in
            guard let input = session.modelInput, let output = model.predict([input])?.first else { return }
            session.apply(output, for: input)
        }
        #else
        throw Unavailable()
        #endif
    }

    /// 兩份輸出差多少：第一名相同的比例、對數機率的平均與最大差距（只比兩邊都列出、機率大於千分之一的字）。
    static func compare(_ a: [ModelOutput], _ b: [ModelOutput]) -> String {
        var cells = 0, same = 0, count = 0
        var total: Float = 0, worst: Float = 0
        for (x, y) in zip(a, b) {
            for (p, q) in zip(x, y) where !p.isEmpty && !q.isEmpty {
                cells += 1
                if p[0].scalar == q[0].scalar { same += 1 }
                let table = Dictionary(uniqueKeysWithValues: q.map { ($0.scalar, $0.logProb) })
                for (scalar, value) in p where value > log(0.001) {
                    guard let other = table[scalar] else { continue }
                    count += 1
                    total += abs(value - other)
                    worst = max(worst, abs(value - other))
                }
            }
        }
        return String(format: "%d 格，第一名相同 %.3f%%，對數機率平均差 %.4f、最多差 %.3f", cells, 100 * Double(same) / Double(max(cells, 1)),
                      total / Float(max(count, 1)), worst)
    }
}
