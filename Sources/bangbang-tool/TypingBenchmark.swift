import BangbangEngine
import BangbangNeural
import Foundation

/// 照打字的速度一鍵一鍵打測試句，量輸入法處理每個音節要多久。用的是輸入法裡同一套程式，只差沒有 App。
enum TypingBenchmark {
    /// gap：每隔幾秒按一個鍵。
    static func run(lm: LanguageModel, items: [Evaluator.Item], contexts: [String], model: LiveModel?, gap: Double) {
        let keys = keyMap()
        let session = InputSession(lm: lm)
        var times: [Double] = []
        var late = 0, right = 0
        func wait() { RunLoop.main.run(until: Date(timeIntervalSinceNow: gap)) }
        for (item, context) in zip(items, contexts) {
            session.reset()
            session.precedingText = context
            for s in item.syllables {
                for (kind, value) in [(0, s.consonant), (1, s.medial), (2, s.rime)] where value > 0 {
                    let starts = !session.isComposing
                    _ = session.handle(.character(keys[[kind, Int(value)]]!, shift: false))
                    if starts { model?.wake() }
                    wait()
                }
                let start = DispatchTime.now().uptimeNanoseconds
                _ = session.handle(s.tone == 1 ? .space : .character(keys[[3, Int(s.tone)]]!, shift: false))
                if let model, let input = session.modelInput {
                    let output = model.solve(input) { output in
                        late += 1
                        session.apply(output, for: input)
                    }
                    if let output { session.apply(output, for: input) }
                }
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                wait()
            }
            if Evaluator.isCorrect(item.expected, session.handle(.enter).commit) { right += 1 }
        }
        times.sort()
        func at(_ p: Double) -> Double { times[min(Int(p * Double(times.count)), times.count - 1)] }
        print(String(format: "%d 句、%d 個音節：每個音節處理時間 中位數 %.1f 毫秒，90%% 在 %.1f 毫秒內，99%% 在 %.1f 毫秒內，最久 %.1f 毫秒；晚到 %d 次；整句 %.1f%%",
                     items.count, times.count, at(0.5), at(0.9), at(0.99), times.last!, late, 100 * Double(right) / Double(items.count)))
        print(String(format: "程式佔用記憶體 %.0f MB", Double(footprint()) / 1048576))
    }

    /// (0 聲母、1 介音、2 韻母、3 聲調, 編號) → 大千鍵盤上的鍵。
    private static func keyMap() -> [[Int]: Character] {
        var map: [[Int]: Character] = [:]
        for key in "1234567890-qwertyuiopasdfghjkl;zxcvbnm,./" {
            switch DaChenLayout.component(for: key) {
            case .consonant(let v)?: map[[0, Int(v)]] = key
            case .medial(let v)?: map[[1, Int(v)]] = key
            case .rime(let v)?: map[[2, Int(v)]] = key
            case .tone(let v)?: map[[3, Int(v)]] = key
            case nil: break
            }
        }
        return map
    }

    /// 「活動監視器」顯示的記憶體用量。
    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
