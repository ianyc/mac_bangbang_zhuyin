import Foundation

/// 神經網路模型沒看夠的讀音，要少扣多少分（設計文件 5.5）。
///
/// 有好幾種讀音的多字詞，訓練資料是照比例抽一種（TrainingDump）。多字詞沒有自己的讀音比例，只能用單字的來推，
/// 和實際的習慣差很多：「媽媽」打 ㄇㄚ ㄇㄚ˙ 抽到的機會不到千分之一（「媽」單獨沒有 ㄇㄚ˙ 這個音），
/// 「一年」打 ㄧˋ ㄋㄧㄢˊ 大約千分之五。模型等於沒看過，就會選「媽嗎」「翌年」。
///
/// 使用者打某個讀音的機會是抽樣的 k 倍時，模型給這個詞的機率也該乘上 k。這裡假設詞庫裡每種讀音至少有 assumedShare 的機會，
/// 算出每個讀音的 log k，讓模型少扣這麼多分。重新訓練時可以改成直接照 assumedShare 抽，就不需要這個修正。
public enum ReadingLift {
    static let assumedShare: Float = 0.2
    /// 單字沒有這個讀音時，當作 log 比例是多少。
    public static let missingWeight: Float = -5
    /// 比例低於多少的讀音，抽樣時再降到十分之一（多字詞用的值）。
    public static let rareLimit: Float = 0.1

    /// 抽樣的比例（總和不一定是 1）。模型檔的讀音比例是給整句選字用的，罕用讀音也要打得出來，所以給得比較寬。
    /// 拿來抽籤會抽到太多：「那」有 5% 變成 ㄋㄚˇ，模型就會在該選「哪」的地方選「那」。比例低於 limit 的讀音再降到十分之一。
    public static func damped(_ weights: [Float], below limit: Float) -> [Float] {
        let total = weights.reduce(0, +)
        return weights.map { $0 / total < limit ? $0 / total * 0.1 : $0 / total }
    }

    /// 詞庫每一個詞條（依 entryWord 的順序）要少扣多少（對數機率），大多是 0。
    static func table(for lm: LanguageModel) -> [Float] {
        let (na, na3) = (Unicode.Scalar("那").value, Syllable("ㄋㄚˇ")!.code)
        func reading(_ scalar: UInt32, _ code: UInt16) -> UInt64 { UInt64(scalar) << 16 | UInt64(code) }
        // 單字各種讀音的比例。
        var single: [UInt64: Float] = [:]
        var known = Set<UInt32>()
        // 每個多字詞有幾種讀音。
        var count = [UInt16](repeating: 0, count: lm.words.count)
        lm.forEachKey { codes, entries in
            for i in entries {
                let word = Int(lm.entryWord[i])
                if codes.count > 1 {
                    count[word] += 1
                } else {
                    lm.words.forEachScalar(word) { scalar in
                        single[reading(scalar, codes[0])] = lm.entryWeight[i]
                        known.insert(scalar)
                    }
                }
            }
        }
        var readings: [UInt32: [(entry: Int, weight: Float, corrected: Bool)]] = [:]
        lm.forEachKey { codes, entries in
            guard codes.count > 1 else { return }
            for i in entries where count[Int(lm.entryWord[i])] > 1 {
                var position = 0
                var weight: Float = 0
                // 「那」唸 ㄋㄚˇ 就是「哪」：照模型的意見，ㄋㄚˇ ㄅㄧㄢ 才會是「哪邊」。
                var corrected = true
                lm.words.forEachScalar(Int(lm.entryWord[i])) { scalar in
                    guard position < codes.count else { return }
                    if known.contains(scalar) { weight += single[reading(scalar, codes[position])] ?? missingWeight }
                    if scalar == na, codes[position] == na3 { corrected = false }
                    position += 1
                }
                readings[lm.entryWord[i], default: []].append((i, exp(weight), corrected))
            }
        }
        var lift = [Float](repeating: 0, count: lm.entryWord.count)
        for list in readings.values {
            let shares = damped(list.map(\.weight), below: rareLimit)
            let total = shares.reduce(0, +)
            for (item, share) in zip(list, shares) where item.corrected && share / total < assumedShare {
                lift[item.entry] = log(assumedShare * total / share)
            }
        }
        return lift
    }
}
