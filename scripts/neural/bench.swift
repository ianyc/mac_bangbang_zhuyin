// 量「重新評分」和「注音直接轉國字」兩種作法，在這台 Mac 上每打一個音要等多久（設計文件 5.5）。
// 權重是亂數：速度只和模型大小、句長、一次算幾句有關，和權重內容無關，所以不用下載模型。
// 用法：swiftc -O scripts/neural/bench.swift -o <輸出檔> && <輸出檔>
// 每次之間停 0.2 秒，模擬打字的節奏（連續跑會讓 GPU／CPU 一直維持高頻率，數字會太漂亮）。
import Accelerate
import Foundation
import Metal
import MetalPerformanceShadersGraph

struct Config {
    let name: String
    let batch, len, dim, heads, ffn, layers: Int
    let causal: Bool
    let vocab: Int
    var params: Int { layers * (4 * dim * dim + 2 * dim * ffn) + vocab * dim }
}

// 亂數權重池：各層取不同位移的片段，避免共用同一塊記憶體。
let poolCount = 40_000_000
var pool = [Float](repeating: 0, count: poolCount)
var seed: UInt32 = 12345
for i in 0..<poolCount {
    seed = seed &* 1_664_525 &+ 1_013_904_223
    pool[i] = (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.07
}
var cursor = 0
func slice(_ n: Int) -> Int {
    if cursor + n > poolCount { cursor = (cursor * 7 + 13) % 4096 }
    defer { cursor += n }
    return cursor
}

func report(_ c: Config, _ device: String, _ ms: [Double]) {
    let s = ms.sorted()
    let line = String(format: "%@｜%d 字｜%@｜中位數 %.1f 毫秒｜九成在 %.1f 毫秒內", c.name, c.len, device, s[s.count / 2], s[Int(Double(s.count) * 0.9)])
    print(line)
    fflush(stdout)
}

let runs = 30
let gap: useconds_t = 200_000

// MARK: GPU（MPSGraph，半精度）

func gpu(_ c: Config, _ device: MTLDevice, _ queue: MTLCommandQueue) {
    let g = MPSGraph()
    let t = MPSDataType.float16
    let (B, L, D, H) = (c.batch, c.len, c.dim, c.heads)
    func const(_ shape: [Int]) -> MPSGraphTensor {
        let n = shape.reduce(1, *)
        let o = slice(n)
        var half = [Float16](repeating: 0, count: n)
        for i in 0..<n { half[i] = Float16(pool[o + i]) }
        let data = half.withUnsafeBufferPointer { Data(buffer: $0) }
        return g.constant(data, shape: shape.map { NSNumber(value: $0) }, dataType: t)
    }
    func ns(_ a: [Int]) -> [NSNumber] { a.map { NSNumber(value: $0) } }
    func dense(_ x: MPSGraphTensor, _ i: Int, _ o: Int) -> MPSGraphTensor {
        g.addition(g.matrixMultiplication(primary: x, secondary: const([i, o]), name: nil), const([1, 1, o]), name: nil)
    }
    func norm(_ x: MPSGraphTensor) -> MPSGraphTensor {
        let mean = g.mean(of: x, axes: [2], name: nil)
        let variance = g.variance(of: x, mean: mean, axes: [2], name: nil)
        return g.normalize(x, mean: mean, variance: variance, gamma: const([1, 1, D]), beta: const([1, 1, D]), epsilon: 1e-5, name: nil)
    }
    let input = g.placeholder(shape: ns([B, L, D]), dataType: t, name: nil)
    var mask: MPSGraphTensor?
    if c.causal {
        var m = [Float16](repeating: 0, count: L * L)
        for i in 0..<L { for j in (i + 1)..<max(L, i + 1) { m[i * L + j] = -1e4 } }
        mask = g.constant(m.withUnsafeBufferPointer { Data(buffer: $0) }, shape: ns([1, 1, L, L]), dataType: t)
    }
    var x = input
    for _ in 0..<c.layers {
        let h = norm(x)
        func split(_ y: MPSGraphTensor) -> MPSGraphTensor {
            g.transposeTensor(g.reshape(y, shape: ns([B, L, H, D / H]), name: nil), dimension: 1, withDimension: 2, name: nil)
        }
        let (q, k, v) = (split(dense(h, D, D)), split(dense(h, D, D)), split(dense(h, D, D)))
        let scale = g.constant(1 / Double(D / H).squareRoot(), dataType: t)
        var s = g.multiplication(g.matrixMultiplication(primary: q, secondary: g.transposeTensor(k, dimension: 2, withDimension: 3, name: nil), name: nil), scale, name: nil)
        if let mask { s = g.addition(s, mask, name: nil) }
        let a = g.matrixMultiplication(primary: g.softMax(with: s, axis: 3, name: nil), secondary: v, name: nil)
        let joined = g.reshape(g.transposeTensor(a, dimension: 1, withDimension: 2, name: nil), shape: ns([B, L, D]), name: nil)
        x = g.addition(x, dense(joined, D, D), name: nil)
        x = g.addition(x, dense(g.reLU(with: dense(norm(x), D, c.ffn), name: nil), c.ffn, D), name: nil)
    }
    let logits = g.matrixMultiplication(primary: norm(x), secondary: const([D, c.vocab]), name: nil)
    let out = g.reductionMaximum(with: g.softMax(with: logits, axis: 2, name: nil), axis: 2, name: nil)
    let shape = MPSGraphShapedType(shape: ns([B, L, D]), dataType: t)
    let exe = g.compile(with: MPSGraphDevice(mtlDevice: device), feeds: [input: shape], targetTensors: [out], targetOperations: nil, compilationDescriptor: nil)
    let buffer = device.makeBuffer(length: B * L * D * 2, options: .storageModeShared)!
    let p = buffer.contents().bindMemory(to: Float16.self, capacity: B * L * D)
    for i in 0..<(B * L * D) { p[i] = Float16(pool[i] * 20) }
    let data = MPSGraphTensorData(buffer, shape: ns([B, L, D]), dataType: t)
    var result = [Float16](repeating: 0, count: B * L)
    func once() -> Double {
        let t0 = DispatchTime.now().uptimeNanoseconds
        autoreleasepool {
            let r = exe.run(with: queue, inputs: [data], results: nil, executionDescriptor: nil)
            r[0].mpsndarray().readBytes(&result, strideBytes: nil)
        }
        return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
    }
    for _ in 0..<5 { _ = once() }
    var ms: [Double] = []
    for _ in 0..<runs { usleep(gap); ms.append(once()) }
    precondition(result.allSatisfy { $0.isFinite && $0 > 0 }, "結果不正常")
    report(c, "GPU", ms)
}

// MARK: CPU（Accelerate，單精度）

func cpu(_ c: Config) {
    let (B, L, D, H, F, V) = (c.batch, c.len, c.dim, c.heads, c.ffn, c.vocab)
    let d = D / H
    let N = B * L
    struct Layer { let qkv, proj, f1, f2: Int }
    let layers = (0..<c.layers).map { _ in Layer(qkv: slice(3 * D * D), proj: slice(D * D), f1: slice(D * F), f2: slice(F * D)) }
    let head = slice(D * V)
    var x = [Float](repeating: 0, count: N * D), h = x, y = x, z = x
    var qkv = [Float](repeating: 0, count: N * 3 * D), f = [Float](repeating: 0, count: N * F)
    var logits = [Float](repeating: 0, count: N * V), s = [Float](repeating: 0, count: L * L)
    var best = [Float](repeating: 0, count: N)
    func mul(_ a: UnsafePointer<Float>, _ w: Int, _ i: Int, _ o: Int, _ r: UnsafeMutablePointer<Float>) {
        pool.withUnsafeBufferPointer {
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(N), Int32(o), Int32(i), 1, a, Int32(i), $0.baseAddress! + w, Int32(o), 0, r, Int32(o))
        }
    }
    func norm(_ a: [Float], _ r: inout [Float]) {
        a.withUnsafeBufferPointer { a in
            r.withUnsafeMutableBufferPointer { r in
                for i in 0..<N {
                    var mean: Float = 0, sd: Float = 0
                    vDSP_normalize(a.baseAddress! + i * D, 1, r.baseAddress! + i * D, 1, &mean, &sd, vDSP_Length(D))
                }
            }
        }
    }
    func softmaxRow(_ p: UnsafeMutablePointer<Float>, _ n: Int) {
        var top: Float = 0, count = Int32(n), sum: Float = 0
        vDSP_maxv(p, 1, &top, vDSP_Length(n))
        var minus = -top
        vDSP_vsadd(p, 1, &minus, p, 1, vDSP_Length(n))
        vvexpf(p, p, &count)
        vDSP_sve(p, 1, &sum, vDSP_Length(n))
        var inverse = 1 / sum
        vDSP_vsmul(p, 1, &inverse, p, 1, vDSP_Length(n))
    }
    func once() -> Double {
        for i in 0..<(N * D) { x[i] = pool[i] * 20 }
        let t0 = DispatchTime.now().uptimeNanoseconds
        for l in layers {
            norm(x, &h)
            mul(h, l.qkv, D, 3 * D, &qkv)
            for b in 0..<B {
                for k in 0..<H {
                    qkv.withUnsafeBufferPointer { q in
                        let base = q.baseAddress! + b * L * 3 * D + k * d
                        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(L), Int32(L), Int32(d), 1 / Float(d).squareRoot(), base, Int32(3 * D), base + D, Int32(3 * D), 0, &s, Int32(L))
                        s.withUnsafeMutableBufferPointer { sp in
                            for i in 0..<L {
                                if c.causal { for j in (i + 1)..<max(L, i + 1) { sp[i * L + j] = -1e4 } }
                                softmaxRow(sp.baseAddress! + i * L, L)
                            }
                        }
                        y.withUnsafeMutableBufferPointer {
                            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(L), Int32(d), Int32(L), 1, s, Int32(L), base + 2 * D, Int32(3 * D), 0, $0.baseAddress! + b * L * D + k * d, Int32(D))
                        }
                    }
                }
            }
            mul(y, l.proj, D, D, &z)
            vDSP_vadd(x, 1, z, 1, &x, 1, vDSP_Length(N * D))
            norm(x, &h)
            mul(h, l.f1, D, F, &f)
            var zero: Float = 0
            f.withUnsafeMutableBufferPointer { vDSP_vthr($0.baseAddress!, 1, &zero, $0.baseAddress!, 1, vDSP_Length(N * F)) }
            mul(f, l.f2, F, D, &z)
            vDSP_vadd(x, 1, z, 1, &x, 1, vDSP_Length(N * D))
        }
        norm(x, &h)
        mul(h, head, D, V, &logits)
        logits.withUnsafeMutableBufferPointer { p in
            for i in 0..<N {
                softmaxRow(p.baseAddress! + i * V, V)
                vDSP_maxv(p.baseAddress! + i * V, 1, &best[i], vDSP_Length(V))
            }
        }
        return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
    }
    for _ in 0..<3 { _ = once() }
    var ms: [Double] = []
    for _ in 0..<runs { usleep(gap); ms.append(once()) }
    precondition(best.allSatisfy { $0.isFinite && $0 > 0 }, "結果不正常")
    report(c, "只用 CPU", ms)
}

let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
print("裝置：\(device.name)")
var configs: [Config] = []
// 直接轉國字：scripts/neural 訓練的模型（12 層、768 維，輸出 8,008 個字；實際只要算候選字，這裡全算，偏保守）。
// 重新評分：ckiplab/gpt2-base-chinese（詞表 21,128），每句 20 個候選（設計文件 5.4）。
for len in [13, 30] {
    configs.append(Config(name: "直接轉國字", batch: 1, len: len, dim: 768, heads: 12, ffn: 3072, layers: 12, causal: false, vocab: 8008))
}
configs.append(Config(name: "重新評分×20 句", batch: 20, len: 13, dim: 768, heads: 12, ffn: 3072, layers: 12, causal: true, vocab: 21128))
for c in configs {
    print(String(format: "（%@：實際 %.1fM 參數）", c.name, Double(c.params) / 1e6))
    gpu(c, device, queue)
    cpu(c)
}
