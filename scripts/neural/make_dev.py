# 從保留文章切出調參數、監看訓練用的句子（PTT 8000 句、維基 4000 句），和測試句沒有重複。
# 測試句 build/heldout.txt 是保留文章的前 20000 句；這裡順便核對兩邊切出來的完全相同。
# 用法：python -I make_dev.py <保留文章資料夾> <build/heldout.txt> <輸出檔>
import sys
import numpy as np

folder, heldout, out = sys.argv[1:4]
tokens = np.fromfile(f"{folder}/tokens.bin", dtype=np.uint16).reshape(-1, 2)
ptt_end = int(open(f"{folder}/sources.tsv", encoding="utf-8").readline().split("\t")[2])
is_char = tokens[:, 1] > 0
edges = np.flatnonzero(np.diff(np.concatenate([[0], is_char.astype(np.int8), [0]]))).reshape(-1, 2)
sentences = []
for a, b in edges.tolist():
    if not 4 <= b - a <= 30:
        continue
    # 接在數字或英文後面的不算句子開頭（同 CorpusCounter.processDocument）。
    k = a - 1
    while k >= 0 and tokens[k, 0] == 0x20 and tokens[k, 1] == 0:
        k -= 1
    if k >= 0 and tokens[k, 1] == 0 and tokens[k, 0] in (1, 2):
        continue
    sentences.append((a, "".join(map(chr, tokens[a:b, 0].tolist()))))
test = open(heldout, encoding="utf-8").read().split("\n")
if [s for _, s in sentences[: len(test)]] != test:
    sys.exit("保留文章切出的句子和測試句不同，語料檔或順序不對")
rest = sentences[len(test):]
known = set(test)
rng = np.random.default_rng(7)
result = []
for part, count in (([s for a, s in rest if a < ptt_end], 8000), ([s for a, s in rest if a >= ptt_end], 4000)):
    part = [s for s in dict.fromkeys(part) if s not in known]
    result += [part[i] for i in sorted(rng.choice(len(part), count, replace=False))]
open(out, "w", encoding="utf-8").write("\n".join(result) + "\n")
print(f"測試句核對相同；寫入 {len(result)} 句：{out}")
