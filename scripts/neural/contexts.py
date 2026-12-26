# 找出每個測試句在原文裡前面的文字（同一行，最多 24 字），給 bangbang-tool merge --context 用。
# 模擬前面的字已經送出、輸入法讀得到的情況。每句一行，前面沒有字就是空行。
# 用法：python -I contexts.py <根目錄 build/neural> <build/heldout.txt> <corpus/news/ey154.json> <build/news-test.txt>
import json
import re
import sys
import numpy as np

LIMIT = 24
root, heldout, news, news_test = sys.argv[1:5]


def from_heldout():
    """保留文章切出的句子與前文，順序和切法同 make_dev.py。"""
    tokens = np.fromfile(f"{root}/heldout/tokens.bin", dtype=np.uint16).reshape(-1, 2)
    # 數字、英文在訓練資料裡併成一格（1、2），還原成任意一個數字、字母就好。
    char = {0: "\n", 1: "0", 2: "a"}
    is_char = tokens[:, 1] > 0
    edges = np.flatnonzero(np.diff(np.concatenate([[0], is_char.astype(np.int8), [0]]))).reshape(-1, 2)
    result = []
    for a, b in edges.tolist():
        if not 4 <= b - a <= 30:
            continue
        k = a - 1
        while k >= 0 and tokens[k, 0] == 0x20 and tokens[k, 1] == 0:
            k -= 1
        if k >= 0 and tokens[k, 1] == 0 and tokens[k, 0] in (1, 2):
            continue
        before = "".join(char.get(c, chr(c)) for c in tokens[max(a - LIMIT, 0):a, 0].tolist())
        result.append(("".join(map(chr, tokens[a:b, 0].tolist())), before.rsplit("\n", 1)[-1], a))
    return result


def from_news():
    """行政院新聞的測試句與前文，切法同 scripts/split-ey-news.py。"""
    result = []
    for i, x in enumerate(json.load(open(news, encoding="utf-8-sig"))):
        if i % 2 == 0:
            continue
        text = x["內容"]
        for m in re.finditer(r"[一-鿿]+", text):
            before = text[: m.start()].rstrip(" ")
            if before and re.match(r"[0-9A-Za-z０-９Ａ-Ｚａ-ｚ]", before[-1]):
                continue
            if 4 <= len(m.group()) <= 30:
                result.append((m.group(), re.split(r"[\r\n]", text[max(m.start() - LIMIT, 0): m.start()])[-1]))
    return result


def write(name, test, pairs):
    if [s for s, _ in pairs] != test:
        sys.exit(f"{name}：原文切出的句子和測試句不同")
    open(f"{root}/eval/{name}.context", "w", encoding="utf-8").write("\n".join(c for _, c in pairs) + "\n")
    print(f"{name}：{len(pairs)} 句，{sum(1 for _, c in pairs if c)} 句前面有字")


lines = lambda path: open(path, encoding="utf-8").read().rstrip("\n").split("\n")
kept = from_heldout()
test = lines(heldout)
write("heldout", test, [(s, c) for s, c, _ in kept[: len(test)]])
rest = kept[len(test):]
where = {}
for s, c, _ in rest:
    where.setdefault(s, c)
dev = lines(f"{root}/dev.txt")
write("dev", dev, [(s, where[s]) for s in dev])
write("news", lines(news_test), from_news())

# 連續段落（PTT、維基各 5 段，每段 1000 句），調整選字記憶的比重用：同一篇文章的詞會重複出現。
ptt_end = int(open(f"{root}/heldout/sources.tsv", encoding="utf-8").readline().split("\t")[2])
blocks = []
for part in ([x for x in rest if x[2] < ptt_end], [x for x in rest if x[2] >= ptt_end]):
    for k in range(5):
        first = len(part) * k // 5
        blocks += part[first: first + 1000]
open(f"{root}/memory.txt", "w", encoding="utf-8").write("\n".join(s for s, _, _ in blocks) + "\n")
write("memory", [s for s, _, _ in blocks], [(s, c) for s, c, _ in blocks])
