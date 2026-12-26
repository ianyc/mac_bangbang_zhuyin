import BangbangEngine
import BangbangNeural
import Foundation

/// 模擬使用者照順序打完整個測試檔：選錯就用候選窗改字（選字記憶會學起來），再打下一句。
/// 用來檢查選字記憶和神經網路模型合在一起時，有沒有真的幫上忙。
final class MemorySimulation {
    struct Result {
        var sentences = 0
        /// 不用改字就全對的句數。
        var exact = 0
        /// 改字的次數。
        var picks = 0
        /// 候選清單裡找不到要的字。
        var stuck = 0
    }

    private let lm: LanguageModel
    private let items: [Evaluator.Item]
    private let contexts: [String]
    #if arch(arm64)
    private let model: NeuralModel
    #endif
    private var cache: [ModelInput: ModelOutput]
    private let lock = NSLock()

    init(lm: LanguageModel, items: [Evaluator.Item], contexts: [String], model path: String) throws {
        self.lm = lm
        self.items = items
        self.contexts = contexts
        // 每句第一次的結果一次算很多句，改字之後的才一句一句算。
        let inputs = Array(Set(zip(items, contexts).map { ModelInput(tokens: $0.syllables.map { .syllable($0) }, context: $1) }))
        cache = Dictionary(uniqueKeysWithValues: zip(inputs, try NeuralRunner.predict(inputs, model: path)))
        #if arch(arm64)
        model = try NeuralModel(file: ModelFile(url: URL(fileURLWithPath: path)))
        #endif
    }

    /// 每種設定各打一遍，同時進行。
    func run(_ settings: [(useMemory: Bool, useModel: Bool)]) -> [Result] {
        var results = [Result](repeating: Result(), count: settings.count)
        results.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let output = buffer
            nonisolated(unsafe) let simulation = self
            DispatchQueue.concurrentPerform(iterations: settings.count) {
                output[$0] = simulation.type(useMemory: settings[$0].useMemory, useModel: settings[$0].useModel)
            }
        }
        return results
    }

    private func type(useMemory: Bool, useModel: Bool) -> Result {
        let session = InputSession(lm: lm, userModel: useMemory ? UserModel(lm: lm, fileURL: nil) : nil)
        var result = Result()
        for (item, context) in zip(items, contexts) {
            session.reset()
            session.precedingText = context
            session.composition.insert(item.syllables.map { .syllable($0) })
            if useModel { refresh(session) }
            let expected = Array(item.expected)
            result.sentences += 1
            if Evaluator.isCorrect(item.expected, session.composition.text) { result.exact += 1 }
            for _ in expected {
                let shown = Array(session.composition.text)
                guard let wrong = shown.indices.first(where: { !Evaluator.equivalent(shown[$0], expected[$0]) }) else { break }
                session.composition.moveCursor(to: wrong)
                _ = session.handle(.down)
                // 選最長、而且每個字都對的詞。
                let list = session.candidateList?.items ?? []
                let right = list.indices.filter { list[$0].start == wrong && list[$0].text == String(expected[wrong..<(wrong + list[$0].length)]) }
                guard let choice = right.max(by: { list[$0].length < list[$1].length }) else {
                    result.stuck += 1
                    break
                }
                for _ in 0..<choice { _ = session.handle(.down) }
                _ = session.handle(.enter)
                result.picks += 1
                if useModel { refresh(session) }
            }
        }
        return result
    }

    private func refresh(_ session: InputSession) {
        guard let input = session.modelInput else { return }
        lock.lock()
        defer { lock.unlock() }
        #if arch(arm64)
        if cache[input] == nil { cache[input] = model.predict([input])?.first }
        #endif
        if let output = cache[input] { session.apply(output, for: input) }
    }
}
