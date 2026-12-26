#if arch(arm64)
@testable import BangbangEngine
import BangbangNeural
import XCTest

/// 用真的神經網路模型檔（build/bangbang.nn，不在 git 裡）測 GPU 推論和背景計算；沒有模型檔時略過。
final class NeuralModelTests: XCTestCase {
    private static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("build/bangbang.nn")

    private func modelURL() throws -> URL {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: NeuralModelTests.url.path), "沒有 build/bangbang.nn")
        return NeuralModelTests.url
    }

    private func input(_ reading: String, after context: String = "") -> ModelInput {
        ModelInput(tokens: Syllable.parseReading(reading)!.map { .syllable($0) }, context: context)
    }

    /// 每格機率最高的字。
    private func best(_ output: ModelOutput) -> String {
        output.compactMap { $0.first }.map { String(Unicode.Scalar($0.scalar)!) }.joined()
    }

    /// 選字會看前後文；已知的字不列候選；候選由高到低、機率加起來不超過 1；一次算一句和一次算很多句結果相同。
    func testPredictions() throws {
        let file = try ModelFile(url: modelURL())
        let single = try NeuralModel(file: file), batch = try NeuralModel(file: file, batch: 4)
        let inputs = [input("ㄅㄨˋ ㄧㄠˋ ㄗㄞˋ ㄐㄧㄚ ㄌㄧˇ ㄗㄞˋ ㄔ ㄧ ㄘˋ"), input("ㄕˋ", after: "明天要去考"), input("ㄕˋ", after: "我住在高雄")]
        let outputs = inputs.map { single.predict([$0])![0] }
        XCTAssertEqual(outputs.map(best), ["不要在家裡再吃一次", "試", "市"])
        XCTAssertEqual(batch.predict(inputs)!.map(best), outputs.map(best))
        for (input, output) in zip(inputs, outputs) {
            XCTAssertEqual(output.count, input.cells.count)
            for (cell, list) in zip(input.cells, output) {
                guard case .syllable = cell else {
                    XCTAssertTrue(list.isEmpty)
                    continue
                }
                XCTAssertTrue((1...NeuralModel.candidatesPerCell).contains(list.count))
                XCTAssertEqual(list.map(\.logProb), list.map(\.logProb).sorted(by: >))
                XCTAssertLessThan(list.reduce(0) { $0 + exp($1.logProb) }, 1.001)
            }
        }
        // 組字區 30 格＋前文 16 格放得下；再長就不算。
        XCTAssertNotNil(single.predict([input(String(repeating: "ㄏㄠˇ ", count: 30), after: String(repeating: "好", count: 40))]))
        XCTAssertNil(single.predict([input(String(repeating: "ㄏㄠˇ ", count: 60))]))
    }

    /// 只打一個詞、沒有前後文：成語、輕聲、變調的唸法都要打得出來（和真的語言模型合併，見 CharacterScores.score）。
    func testWordsTypedAlone() throws {
        let model = try NeuralModel(file: ModelFile(url: modelURL()))
        let file = NeuralModelTests.url.deletingLastPathComponent().appendingPathComponent("bangbang-v3.lm")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "沒有 build/bangbang-v3.lm")
        let decoder = Decoder(lm: try LanguageModel.load(from: file))
        for (reading, expected) in [
            ("ㄇㄚ ㄇㄚ˙", "媽媽"), ("ㄇㄚ ㄇㄚ", "媽媽"), ("ㄍㄜ ㄍㄜ˙", "哥哥"), ("ㄧˋ ㄋㄧㄢˊ", "一年"), ("ㄧ ㄋㄧㄢˊ", "一年"), ("ㄋㄚˇ ㄅㄧㄢ", "哪邊"),
            ("ㄧˋ ㄩㄢˊ ㄈㄨˋ ㄕˇ", "一元復始"), ("ㄅㄠˋ ㄒㄧㄣ ㄐㄧㄡˋ ㄏㄨㄛˇ", "抱薪救火"), ("ㄚ ㄦˇ ㄅㄚ ㄋㄧˊ ㄧㄚˋ", "阿爾巴尼亞"),
        ] {
            let tokens = Syllable.parseReading(reading)!.map { Token.syllable($0) }
            let input = ModelInput(tokens: tokens)
            let scores = CharacterScores(try XCTUnwrap(model.predict([input])?.first), for: input)
            XCTAssertEqual(decoder.decode(tokens, scores: scores).map(\.text).joined(), expected, reading)
        }
    }

    /// 背景計算：來得及就直接回傳；來不及的晚點在主執行緒通知；沒有模型檔時一律沒有結果。
    func testLiveModel() throws {
        XCTAssertEqual(LiveModel(url: URL(fileURLWithPath: "/不存在/bangbang.nn")).status, .missing)
        let model = LiveModel(url: try modelURL())
        XCTAssertEqual(model.status, .loading)
        XCTAssertNil(model.solve(input("ㄋㄧˇ ㄏㄠˇ")) { _ in XCTFail("還沒載入完，不會再通知") })
        XCTAssertEqual(finish(model), .ready)
        model.wake()

        // 結果不是直接回傳，就是晚點通知，兩者剛好一次。
        for _ in 0..<5 {
            let finished = expectation(description: "算完")
            if let output = model.solve(input("ㄋㄧˇ ㄏㄠˇ"), late: { output in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertEqual(self.best(output), "你好")
                finished.fulfill()
            }) {
                XCTAssertEqual(best(output), "你好")
                finished.fulfill()
            }
            wait(for: [finished], timeout: 5)
        }
    }

    /// 等背景載入結束，回傳狀態。
    private func finish(_ model: LiveModel) -> LiveModel.Status {
        let deadline = Date(timeIntervalSinceNow: 20)
        while model.status == .loading, Date() < deadline { usleep(1000) }
        return model.status
    }

    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bangbang-nn-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// 載入時當掉過一次會再試；連續兩次就不再載入。載入成功後記號檔會刪掉。
    func testStopsLoadingAfterTwoCrashes() throws {
        let url = try temporaryDirectory().appendingPathComponent("bangbang.nn")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: modelURL())
        let marker = url.appendingPathExtension("loading")
        try "2".write(to: marker, atomically: true, encoding: .utf8)
        XCTAssertEqual(LiveModel(url: url).status, .failed)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "2")
        try "1".write(to: marker, atomically: true, encoding: .utf8)
        let model = LiveModel(url: url)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "2", "載入期間記著")
        XCTAssertEqual(finish(model), .ready)
        // 狀態先變成 ready，記號檔緊接著刪。
        let deadline = Date(timeIntervalSinceNow: 5)
        while FileManager.default.fileExists(atPath: marker.path), Date() < deadline { usleep(1000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    /// 壞掉或不完整的檔案：說無法載入，不會當掉。
    func testBrokenFile() throws {
        let dir = try temporaryDirectory()
        let head = try FileHandle(forReadingFrom: modelURL()).read(upToCount: 1 << 20)!
        for (name, data) in [("空的", Data()), ("不是模型", Data(repeating: 7, count: 1 << 16)), ("只有前面", head)] {
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            XCTAssertThrowsError(try ModelFile(url: url), name)
        }
        let model = LiveModel(url: dir.appendingPathComponent("只有前面"))
        XCTAssertEqual(finish(model), .failed)
        XCTAssertNil(model.solve(input("ㄋㄧˇ ㄏㄠˇ")) { _ in XCTFail("沒有模型") })
    }
}
#endif
