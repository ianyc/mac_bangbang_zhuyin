#if arch(arm64)
import Accelerate
import BangbangEngine
import Foundation
import Metal
import MetalPerformanceShadersGraph

/// 在 GPU 上執行注音轉國字模型（BERT 編碼器，見 scripts/neural/model.py 與設計文件 5.5）。
///
/// - 查向量表和最後算各個候選字的分數在 CPU 上做：只要讀用得到的幾列，也能用單精度算。中間的 12 層在 GPU 上用半精度算。
/// - 權重直接用 mmap 的檔案，不複製。
/// - 不能同時從多個執行緒呼叫 predict。
public final class NeuralModel {
    public enum ModelError: Error { case noDevice, tooLong }

    /// 每格最多列出幾個候選字。權重是用這個數字調出來的（設計文件 5.5）。
    public static let candidatesPerCell = 24

    private let file: ModelFile
    private let queue: MTLCommandQueue
    private let programs: [Program]
    private let batch: Int

    /// 一種長度的計算圖。
    private struct Program {
        let length: Int
        let executable: MPSGraphExecutable
        let input, mask: MTLBuffer
        let inputs: [MPSGraphTensorData]
    }

    /// batch：一次算幾句。lengths：編好哪幾種長度，句子補空格到放得下的最短一種。
    public init(file: ModelFile, batch: Int = 1, lengths: [Int] = [16, 32, 48]) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw ModelError.noDevice }
        self.file = file
        self.queue = queue
        self.batch = batch
        var weights: [MTLBuffer] = []
        for w in file.weights {
            guard let buffer = device.makeBuffer(bytesNoCopy: w.pointer, length: w.byteCount, options: .storageModeShared, deallocator: nil) else {
                throw ModelError.noDevice
            }
            weights.append(buffer)
        }
        programs = try lengths.filter { $0 <= file.config.positions }.sorted().map { length in
            try NeuralModel.compile(file, weights, device: device, batch: batch, length: length)
        }
    }

    /// 最長的輸入（含頭尾兩個記號）。
    public var maxCells: Int { (programs.last?.length ?? 0) - 2 }

    /// 每種長度先算一次：第一次執行時系統才會真的編譯，要幾十到幾百毫秒。
    public func warmUp() {
        for p in programs { run(p) }
    }

    /// 算出每個音節最可能的字。inputs 不能比 batch 多、也不能比 maxCells 長。GPU 算錯（不是有限的數字）時回傳 nil。
    public func predict(_ inputs: [ModelInput]) -> [ModelOutput]? {
        let longest = inputs.map(\.cells.count).max() ?? 0
        guard !inputs.isEmpty, inputs.count <= batch, let program = programs.first(where: { $0.length >= longest + 2 }) else { return nil }
        let c = file.config, length = program.length, d = c.hidden
        let x = program.input.contents().bindMemory(to: Float16.self, capacity: batch * length * d)
        let mask = program.mask.contents().bindMemory(to: Float16.self, capacity: batch * length)
        for b in 0..<batch {
            let cells = b < inputs.count ? inputs[b].cells : []
            for i in 0..<length {
                mask[b * length + i] = i < cells.count + 2 ? 0 : -1e4
                // 0 是 [CLS]、1 是 [SEP]；補的空格也填 [SEP]，反正會被遮住。
                let row: Int
                if i == 0 {
                    row = 0
                } else if i <= cells.count {
                    switch cells[i - 1] {
                    case .character(let code): row = Int(file.charID[Int(code)])
                    case .syllable(let code): row = c.chars + file.syllableID(code)
                    }
                } else {
                    row = 1
                }
                let e = file.embedding.baseAddress! + row * d, p = file.position.baseAddress! + i * d
                let out = x + (b * length + i) * d
                for k in 0..<d { out[k] = Float16(Float(e[k]) + p[k]) }
            }
        }
        let hidden = run(program)
        var outputs: [ModelOutput] = []
        for (b, input) in inputs.enumerated() {
            var output: ModelOutput = []
            for (i, cell) in input.cells.enumerated() {
                guard case .syllable(let code) = cell else {
                    output.append([])
                    continue
                }
                guard let list = rank(syllable: file.syllableID(code), hidden: hidden, at: (b * length + i + 1) * d) else { return nil }
                output.append(list)
            }
            outputs.append(output)
        }
        return outputs
    }

    /// 這個音節的候選字，依對數機率由高到低，最多 candidatesPerCell 個。
    private func rank(syllable: Int, hidden: [Float16], at offset: Int) -> [(scalar: UInt32, logProb: Float)]? {
        let d = file.config.hidden
        let range = Int(file.candidateStart[syllable])..<Int(file.candidateStart[syllable + 1])
        guard !range.isEmpty else { return [] }
        var h = [Float](repeating: 0, count: d), row = h
        hidden.withUnsafeBufferPointer { NeuralModel.widen($0.baseAddress! + offset, &h) }
        var list: [(scalar: UInt32, logProb: Float)] = []
        list.reserveCapacity(range.count)
        for k in range {
            let id = Int(file.candidates[k])
            NeuralModel.widen(file.embedding.baseAddress! + id * d, &row)
            var s: Float = 0
            vDSP_dotpr(h, 1, row, 1, &s, vDSP_Length(d))
            s += file.bias[id]
            guard s.isFinite else { return nil }
            list.append((file.scalars[id], s))
        }
        list.sort { $0.logProb > $1.logProb }
        let top = list[0].logProb
        let total = top + log(list.reduce(Float(0)) { $0 + exp($1.logProb - top) })
        return list.prefix(NeuralModel.candidatesPerCell).map { ($0.scalar, $0.logProb - total) }
    }

    private static func widen(_ source: UnsafePointer<Float16>, _ target: inout [Float]) {
        let count = target.count
        target.withUnsafeMutableBytes { t in
            var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source), height: 1, width: vImagePixelCount(count), rowBytes: count * 2)
            var to = vImage_Buffer(data: t.baseAddress!, height: 1, width: vImagePixelCount(count), rowBytes: count * 4)
            vImageConvert_Planar16FtoPlanarF(&from, &to, vImage_Flags(kvImageDoNotTile))
        }
    }

    @discardableResult
    private func run(_ p: Program) -> [Float16] {
        var hidden = [Float16](repeating: 0, count: batch * p.length * file.config.hidden)
        autoreleasepool {
            let result = p.executable.run(with: queue, inputs: p.inputs, results: nil, executionDescriptor: nil)
            result[0].mpsndarray().readBytes(&hidden, strideBytes: nil)
        }
        return hidden
    }

    // MARK: - 計算圖

    private static func compile(_ file: ModelFile, _ weights: [MTLBuffer], device: MTLDevice, batch: Int, length: Int) throws -> Program {
        let c = file.config, type = MPSDataType.float16
        let g = MPSGraph()
        func ns(_ shape: [Int]) -> [NSNumber] { shape.map { NSNumber(value: $0) } }
        func scalar(_ v: Double) -> MPSGraphTensor { g.constant(v, dataType: type) }
        var data: [MPSGraphTensor: MPSGraphTensorData] = [:]
        var next = 0
        func weight() -> MPSGraphTensor {
            defer { next += 1 }
            let shape = ns(file.weights[next].shape)
            let p = g.placeholder(shape: shape, dataType: type, name: nil)
            data[p] = MPSGraphTensorData(weights[next], shape: shape, dataType: type)
            return p
        }
        func dense(_ x: MPSGraphTensor) -> MPSGraphTensor {
            let w = weight(), b = weight()
            return g.addition(g.matrixMultiplication(primary: x, secondary: w, name: nil), b, name: nil)
        }
        func norm(_ x: MPSGraphTensor) -> MPSGraphTensor {
            let shape = ns([1, 1, c.hidden])
            let gamma = g.reshape(weight(), shape: shape, name: nil), beta = g.reshape(weight(), shape: shape, name: nil)
            let mean = g.mean(of: x, axes: [2], name: nil)
            let variance = g.variance(of: x, mean: mean, axes: [2], name: nil)
            return g.normalize(x, mean: mean, variance: variance, gamma: gamma, beta: beta, epsilon: 1e-7, name: nil)
        }
        func gelu(_ x: MPSGraphTensor) -> MPSGraphTensor {
            let e = g.erf(with: g.multiplication(x, scalar(0.5.squareRoot()), name: nil), name: nil)
            return g.multiplication(g.multiplication(x, scalar(0.5), name: nil), g.addition(e, scalar(1), name: nil), name: nil)
        }

        let head = c.hidden / c.heads
        let input = g.placeholder(shape: ns([batch, length, c.hidden]), dataType: type, name: nil)
        let mask = g.placeholder(shape: ns([batch, 1, 1, length]), dataType: type, name: nil)
        var x = norm(input)
        for _ in 0..<c.layers {
            let qkv = g.transposeTensor(g.reshape(dense(x), shape: ns([batch, length, 3 * c.heads, head]), name: nil),
                                        dimension: 1, withDimension: 2, name: nil)
            func part(_ i: Int) -> MPSGraphTensor { g.sliceTensor(qkv, dimension: 1, start: i * c.heads, length: c.heads, name: nil) }
            let q = g.multiplication(part(0), scalar(1 / Double(head).squareRoot()), name: nil)
            let k = g.transposeTensor(part(1), dimension: 2, withDimension: 3, name: nil)
            let s = g.addition(g.matrixMultiplication(primary: q, secondary: k, name: nil), mask, name: nil)
            let a = g.matrixMultiplication(primary: g.softMax(with: s, axis: 3, name: nil), secondary: part(2), name: nil)
            let joined = g.reshape(g.transposeTensor(a, dimension: 1, withDimension: 2, name: nil), shape: ns([batch, length, c.hidden]), name: nil)
            x = norm(g.addition(x, dense(joined), name: nil))
            x = norm(g.addition(x, dense(gelu(dense(x))), name: nil))
        }
        let output = norm(gelu(dense(x)))
        precondition(next == file.weights.count)

        guard let inputBuffer = device.makeBuffer(length: batch * length * c.hidden * 2, options: .storageModeShared),
              let maskBuffer = device.makeBuffer(length: batch * length * 2, options: .storageModeShared) else { throw ModelError.noDevice }
        data[input] = MPSGraphTensorData(inputBuffer, shape: input.shape!, dataType: type)
        data[mask] = MPSGraphTensorData(maskBuffer, shape: mask.shape!, dataType: type)
        // level0：只用 GPU，不花時間試著分配到其他晶片；速度一樣，第一次執行快很多。
        let options = MPSGraphCompilationDescriptor()
        options.optimizationLevel = .level0
        let executable = g.compile(with: MPSGraphDevice(mtlDevice: device),
                                   feeds: data.mapValues { MPSGraphShapedType(shape: $0.shape, dataType: type) },
                                   targetTensors: [output], targetOperations: nil, compilationDescriptor: options)
        let order = executable.feedTensors ?? []
        return Program(length: length, executable: executable, input: inputBuffer, mask: maskBuffer, inputs: order.compactMap { data[$0] })
    }
}
#endif
