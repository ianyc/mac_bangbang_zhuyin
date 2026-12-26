# 從 tokens.bin／chunks.bin 組出訓練用的批次。
#
# 每一段（chunk）模擬一次組字：[CLS] 前文 組字區 [SEP]
#   - 前文：組字區前面已經送出的字（一半的機率有，最多 CONTEXT 格，不跨過換行），以「已知的字」輸入。
#   - 組字區：注音；標點、數字、英文是已知的。
#   - 少數段落會隨機公布幾個字，模擬使用者手動選過字。
# 同一批的長度都相同，不需要補空格。
import queue
import threading
import numpy as np

CONTEXT = 16


class Vocab:
    def __init__(self, path):
        z = np.load(path)
        self.table = z["table"].tolist()
        self.first_output = int(z["first_output"])
        self.rows, self.char_id, self.syllable_id = z["rows"], z["char_id"], z["syllable_id"]
        self.codes, self.candidates, self.prior = z["codes"], z["candidates"], z["prior"]
        self.size, self.syllables = len(self.table), len(self.codes)
        self.cls, self.sep, self.unknown = 0, 1, 2
        self.index = {c: i for i, c in enumerate(self.table)}
        self.has_candidates = self.candidates.any(1)


class Dataset:
    def __init__(self, directory, vocab):
        self.vocab = vocab
        self.tokens = np.memmap(f"{directory}/tokens.bin", dtype=np.uint16, mode="r").reshape(-1, 2)
        self.chunks = np.fromfile(f"{directory}/chunks.bin", dtype=np.uint32).reshape(-1, 2)
        self.sources = [l.rstrip("\n").split("\t") for l in open(f"{directory}/sources.tsv", encoding="utf-8")]

    def chunk_range(self, word):
        """路徑含有 word 的語料檔，在 chunks 裡的編號範圍。"""
        parts = [np.arange(int(s[3]), int(s[4])) for s in self.sources if word in s[0]]
        return np.concatenate(parts) if parts else np.zeros(0, np.int64)

    def available_context(self, start):
        """每個位置前面有幾格可以當前文（最多 CONTEXT 格，遇到換行或文章開頭為止）。"""
        at = start[:, None] - 1 - np.arange(CONTEXT)
        t = self.tokens[np.maximum(at, 0)]
        stop = (at < 0) | ((t[..., 0] == 0) & (t[..., 1] == 0))
        return np.where(stop.any(1), stop.argmax(1), CONTEXT)

    def build(self, start, context, length, rng=None, reveal=0.0):
        """start：組字區開始的格數；context：各自的前文格數；length：前文＋組字區的長度（全部相同）。
        回傳 x（輸入編號）、syllable（要計分的音節，不計分是 0）、target（正確的字）。"""
        v = self.vocab
        at = (start - context)[:, None] + np.arange(length)
        t = self.tokens[at]
        char = v.char_id[t[..., 0]].astype(np.int64)
        syllable = v.syllable_id[t[..., 1] & 0x7FFF].astype(np.int64)
        composing = np.arange(length) >= context[:, None]
        asked = composing & (syllable > 0)
        if reveal > 0:
            # 每段隨機決定要不要公布；要公布的段落裡，每個字有一成五的機率公布。
            some = rng.random(len(start)) < reveal
            asked &= ~(some[:, None] & (rng.random(asked.shape) < 0.15))
        x = np.where(asked, v.size + syllable, char)
        # 正確的字不在字表裡（極少），或這個音節沒有任何候選字時不計分。
        scored = asked & v.candidates[syllable, char]
        b = len(start)
        full = np.empty((b, length + 2), np.int64)
        full[:, 0], full[:, 1:-1], full[:, -1] = v.cls, x, v.sep
        pad = np.zeros((b, 1), np.int64)
        return (full, np.concatenate([pad, np.where(scored, syllable, 0), pad], 1),
                np.concatenate([pad, np.where(scored, char, 0), pad], 1))


def batches(data, order, budget, seed, context=0.33, reveal=0.15, block=65536, first_block=0):
    """依 order 的順序取段落，湊成每批約 budget 格的批次。回傳（第幾個 block, x, syllable, target）。"""
    waiting = {}
    for number in range(first_block, (len(order) + block - 1) // block):
        rng = np.random.default_rng([seed, number])
        first = number * block
        c = data.chunks[np.sort(order[first:first + block])].astype(np.int64)
        start, n = c[:, 0], c[:, 1]
        want = rng.integers(1, CONTEXT + 1, len(c)) * (rng.random(len(c)) < context)
        ctx = np.minimum(want, data.available_context(start))
        length = ctx + n
        ready = []
        for size in np.unique(length).tolist():
            pick = np.flatnonzero(length == size)
            rows = np.stack([start[pick], ctx[pick]], 1)
            if size in waiting:
                rows = np.concatenate([waiting[size], rows])
            rows = rows[rng.permutation(len(rows))]
            count = max(budget // (size + 2), 1)
            full = len(rows) // count * count
            ready += [(size, rows[i:i + count]) for i in range(0, full, count)]
            waiting[size] = rows[full:]
        for i in rng.permutation(len(ready)):
            size, rows = ready[i]
            yield (number, *data.build(rows[:, 0], rows[:, 1], size, rng, reveal))


def prefetch(iterator, depth=16):
    """在另一個執行緒先準備好批次。"""
    q = queue.Queue(depth)
    end = object()

    def work():
        for item in iterator:
            q.put(item)
        q.put(end)

    threading.Thread(target=work, daemon=True).start()
    while (item := q.get()) is not end:
        yield item
