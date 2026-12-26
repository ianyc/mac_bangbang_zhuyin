import BangbangEngine
import Foundation

/// 輸入法用的神經網路模型：載入和計算都在背景，主執行緒最多等一小段時間。只能從主執行緒呼叫。
///
/// 沒有模型檔、還在載入、或不是 Apple 晶片時，solve 一律回傳 nil，輸入法照舊只用語言模型。
public final class LiveModel {
    public enum Status { case missing, loading, ready, failed }

    /// 最多等幾秒。通常十幾毫秒就算完，等一下畫面就只更新一次，字不會閃；
    /// 等不到就先顯示語言模型的結果，算完再更新。
    public static let patience = 0.03

    private final class Job {
        let input: ModelInput
        let done = DispatchSemaphore(value: 0)
        var finished = false
        var output: ModelOutput?
        var late: ((ModelOutput) -> Void)?

        init(_ input: ModelInput) { self.input = input }
    }

    private let queue = DispatchQueue(label: "bangbang.model", qos: .userInteractive)
    /// 保護以下四個欄位和 Job 的內容。
    private let lock = NSLock()
    private var state = Status.missing
    private var newest: Job?
    private var lastDuration = 0.0
    /// 上次開始算的時間（開機後幾秒）。
    private var lastUsed = 0.0

    public var status: Status { lock.withLock { state } }

    #if arch(arm64)
    /// 只在 queue 上使用。
    private var model: NeuralModel?

    public init(url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        // 載入期間留一個記號檔，寫著連續幾次沒載入完。載入時整個程式當掉（例如系統更新後 GPU 程式庫出錯）的話，
        // 輸入法會一直重啟又當掉；連續兩次就不再載入，至少還能打字。重新安裝會清掉記號（scripts/install.sh）。
        let marker = url.appendingPathExtension("loading")
        let unfinished = (try? String(contentsOf: marker, encoding: .utf8)).flatMap { Int($0) } ?? 0
        guard unfinished < 2 else {
            NSLog("BangbangZhuyin: 神經網路模型連續 \(unfinished) 次沒有載入完，這次不載入（\(marker.path)）")
            state = .failed
            return
        }
        try? String(unfinished + 1).write(to: marker, atomically: true, encoding: .utf8)
        state = .loading
        queue.async { [self] in
            defer { try? FileManager.default.removeItem(at: marker) }
            do {
                let loaded = try NeuralModel(file: ModelFile(url: url))
                loaded.warmUp()
                model = loaded
                lock.withLock { state = .ready }
            } catch {
                NSLog("BangbangZhuyin: 無法載入神經網路模型：\(error)")
                lock.withLock { state = .failed }
            }
        }
    }

    /// 開始組字時呼叫。一陣子沒用的話，在背景先空算一次：很久沒用時權重可能已經被系統踢出記憶體，要從硬碟讀回來。
    /// 打第一個注音鍵時就開始讀，打完第一個音時通常就讀好了。
    public func wake() {
        let idle = lock.withLock { state == .ready && ProcessInfo.processInfo.systemUptime - lastUsed > 5 }
        if idle { queue.async { [self] in _ = model?.predict([ModelInput(tokens: [])]) } }
    }

    /// 算出 input 每一格最可能的字。時間內算完就直接回傳；來不及時回傳 nil，算完再到主執行緒呼叫 late。
    /// 又有新的要求時，還沒開始算的舊要求直接丟掉，不會呼叫 late。
    public func solve(_ input: ModelInput, late: @escaping (ModelOutput) -> Void) -> ModelOutput? {
        let job = Job(input)
        lock.lock()
        // 上一次就太慢（例如低耗電模式）的話，這次不等：等了也是白等，只會拖慢打字。
        let worthWaiting = lastDuration < LiveModel.patience
        guard state == .ready else {
            lock.unlock()
            return nil
        }
        newest = job
        lastUsed = ProcessInfo.processInfo.systemUptime
        lock.unlock()
        queue.async { [self] in run(job) }
        if worthWaiting { _ = job.done.wait(timeout: .now() + LiveModel.patience) }
        return lock.withLock {
            if !job.finished { job.late = late }
            return job.output
        }
    }

    private func run(_ job: Job) {
        guard lock.withLock({ newest === job }) else { return }
        let start = DispatchTime.now().uptimeNanoseconds
        let output = model?.predict([job.input])?.first
        let duration = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        let late = lock.withLock {
            lastDuration = duration
            job.output = output
            job.finished = true
            return job.late
        }
        job.done.signal()
        if let output, let late { DispatchQueue.main.async { late(output) } }
    }
    #else
    public init(url: URL) {}

    public func wake() {}

    public func solve(_ input: ModelInput, late: @escaping (ModelOutput) -> Void) -> ModelOutput? { nil }
    #endif
}
