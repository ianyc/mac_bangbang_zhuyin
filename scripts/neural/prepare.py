# 由訓練資料與 CKIP 的字表決定模型的字表、音節表，並統計每個音節念成各個字的比例。
# 用法：python -I prepare.py <訓練資料夾> <CKIP 資料夾> <輸出 vocab.npz>
import sys
from concurrent.futures import ProcessPoolExecutor
import numpy as np

DATA, BERT, OUT = sys.argv[1:4]
BLOCK = 16_000_000
MIN_NEW = 20     # CKIP 沒有的字，出現這麼多次才收
SPECIAL = ["[CLS]", "[SEP]", "[UNK]", "<數字>", "<英文>", "<空白>"]


def count(start):
    t = np.memmap(f"{DATA}/tokens.bin", dtype=np.uint16, mode="r").reshape(-1, 2)[start:start + BLOCK]
    key = t[:, 0].astype(np.uint32) << 16 | (t[:, 1] & 0x7FFF)
    return np.unique(key, return_counts=True)


def main():
    total = np.memmap(f"{DATA}/tokens.bin", dtype=np.uint16, mode="r").size // 2
    counts = {}
    with ProcessPoolExecutor(5) as pool:
        for keys, n in pool.map(count, range(0, total, BLOCK)):
            for k, c in zip(keys.tolist(), n.tolist()):
                counts[k] = counts.get(k, 0) + c
    bert = {l.rstrip("\n"): i for i, l in enumerate(open(f"{BERT}/vocab.txt", encoding="utf-8"))}
    lexicon = [l.rstrip("\n").split("\t") for l in open(f"{DATA}/lexicon.tsv", encoding="utf-8")]
    codes = sorted({int(l[0]) for l in lexicon})
    syllable = {c: i + 1 for i, c in enumerate(codes)}
    char_count, literal_count = {}, {}
    for k, c in counts.items():
        ch, code = chr(k >> 16), k & 0x7FFF
        d = char_count if code else literal_count
        d[ch] = d.get(ch, 0) + c
    lexical = {l[2] for l in lexicon if len(l[2]) == 1 and ord(l[2]) < 0x10000}
    outputs = sorted(c for c in lexical if c in bert or char_count.get(c, 0) >= MIN_NEW)
    literals = sorted(c for c, n in literal_count.items() if c in bert and n >= 100 and c not in lexical and ord(c) > 2)
    # 前面是只會出現在輸入的符號，後面是可以輸出的字。
    table = SPECIAL + literals + outputs
    index = {c: i for i, c in enumerate(table)}
    first = len(SPECIAL) + len(literals)
    rows = np.array([bert.get(c, -1) for c in table], np.int64)
    # 數字、英文、空白用 CKIP 字表裡的單一字元代表（CKIP 沒有空白；PTT 的空白多半等於逗號）。
    rows[index["<數字>"]], rows[index["<英文>"]], rows[index["<空白>"]] = bert["1"], bert["a"], bert["，"]
    char_id = np.full(65536, index["[UNK]"], np.uint16)
    for c, i in index.items():
        if len(c) == 1:
            char_id[ord(c)] = i
    char_id[1], char_id[2], char_id[0x20] = index["<數字>"], index["<英文>"], index["<空白>"]
    syllable_id = np.zeros(32768, np.uint16)
    for c, i in syllable.items():
        syllable_id[c] = i
    S, V = len(codes), len(table)
    candidates = np.zeros((S + 1, V), bool)
    prior = np.zeros((S + 1, V), np.float32)
    for l in lexicon:
        if l[2] in index:
            candidates[syllable[int(l[0])], index[l[2]]] = True
            prior[syllable[int(l[0])], index[l[2]]] = 0.01
    for k, c in counts.items():
        ch, code = chr(k >> 16), k & 0x7FFF
        if code and ch in index:
            prior[syllable[code], index[ch]] += c
    empty = [c for c in codes if not candidates[syllable[c]].any()]
    prior /= np.maximum(prior.sum(1, keepdims=True), 1e-9)
    np.savez_compressed(OUT, table=np.array(table), first_output=first, rows=rows, char_id=char_id, syllable_id=syllable_id,
                        codes=np.array(codes, np.uint16), candidates=candidates, prior=prior)
    seen = sum(char_count.values())
    left = sum(n for c, n in char_count.items() if c not in index)
    print(f"輸入符號 {first}、可輸出的字 {V - first}（其中 CKIP 沒有的 {(rows[first:] < 0).sum()}）、音節 {S}（沒有任何字的 {len(empty)}）")
    print(f"訓練資料的國字 {seen} 個，字表沒收的 {left} 個（{100 * left / seen:.4f}%）")
    totals = np.zeros(S + 1)
    for k, c in counts.items():
        if k & 0x7FFF:
            totals[syllable[k & 0x7FFF]] += c
    share = totals / totals.sum()
    print(f"每格平均 {(share * candidates.sum(1)).sum():.1f} 個候選字；只看讀音與字頻時的逐字正確率 {100 * (share * prior.max(1)).sum():.1f}%")


if __name__ == "__main__":
    main()
