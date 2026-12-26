# 找出原封不動出現在訓練資料裡的測試句（轉錄文、常用句、公告的固定文句）。
# 評測時另外列出「沒出現過」的部分，避免把背下來的句子當成進步。
# 用法：python -I overlap.py <訓練資料夾> <測試句檔> <輸出檔：每行 0 或 1> [...]
import sys
from concurrent.futures import ProcessPoolExecutor
import numpy as np

DATA = sys.argv[1]
BLOCK = 24_000_000
BASE = 0x9E3779B97F4A7C15 | 1  # 奇數，mod 2^64 有反元素


def powers(base, n):
    p = np.empty(n, np.uint64)
    p[0] = 1
    p[1:] = np.uint64(base)
    return np.multiply.accumulate(p)


def scan(start, wanted):
    """這一塊裡出現過的（長度, 雜湊值）。"""
    tokens = np.memmap(f"{DATA}/tokens.bin", dtype=np.uint16, mode="r").reshape(-1, 2)
    block = np.asarray(tokens[start:start + BLOCK + 32])
    n = len(block)
    # 只比對國字，其他字元用不會重複的值，免得跨過標點也算相同。
    value = block[:, 0].astype(np.uint64) + 1
    value[block[:, 1] == 0] = np.uint64(1 << 40)
    prefix = np.zeros(n + 1, np.uint64)
    np.cumsum(value * powers(BASE, n), out=prefix[1:])
    inverse = powers(pow(BASE, -1, 1 << 64), n)
    found = {}
    for length, hashes in wanted.items():
        if n < length:
            continue
        h = (prefix[length:] - prefix[:-length]) * inverse[: n - length + 1]
        table = np.zeros(1 << 20, bool)
        table[(hashes >> np.uint64(44)).astype(np.int64)] = True
        h = h[table[(h >> np.uint64(44)).astype(np.int64)]]
        found[length] = np.intersect1d(h, hashes)
    return found


def main():
    pairs = list(zip(sys.argv[2::2], sys.argv[3::2]))
    files = {}
    wanted = {}
    for path, _ in pairs:
        lines = [l.split("|")[0].strip() for l in open(path, encoding="utf-8")]
        items = [l for l in lines if l and not l.startswith("#")]
        p = powers(BASE, 256)
        hashes = [int(np.sum((np.array([ord(c) for c in s], np.uint64) + np.uint64(1)) * p[: len(s)], dtype=np.uint64)) for s in items]
        files[path] = (items, hashes)
        for s, h in zip(items, hashes):
            wanted.setdefault(len(s), set()).add(h)
    wanted = {k: np.array(sorted(v), np.uint64) for k, v in wanted.items()}
    total = np.memmap(f"{DATA}/tokens.bin", dtype=np.uint16, mode="r").size // 2
    seen = {k: set() for k in wanted}
    with ProcessPoolExecutor(5) as pool:
        for found in pool.map(scan, range(0, total, BLOCK), [wanted] * len(range(0, total, BLOCK))):
            for k, v in found.items():
                seen[k].update(v.tolist())
    for path, out in pairs:
        items, hashes = files[path]
        flags = [int(h in seen[len(s)]) for s, h in zip(items, hashes)]
        open(out, "w").write("\n".join(map(str, flags)) + "\n")
        print(f"{path}：{len(items)} 句，其中 {sum(flags)} 句（{100 * sum(flags) / len(items):.1f}%）原封不動出現在訓練資料裡")
        for lo, hi in ((1, 6), (7, 10), (11, 15), (16, 30)):
            group = [f for s, f in zip(items, flags) if lo <= len(s) <= hi]
            if group:
                print(f"  {lo}～{hi} 字：{len(group)} 句，出現過 {100 * sum(group) / len(group):.1f}%")


if __name__ == "__main__":
    main()
