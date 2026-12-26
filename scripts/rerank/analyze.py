# 重新評分的結果分析：原本的分數和預訓練模型的分數加權合併，看整句正確率的變化。
# 新分數 = 讀音比例 + α×(原本分數 − 讀音比例) + β×(模型分數 + γ×句尾分數 − 未知字扣分×未知字數)
# α、β、γ 在調整組（每 5 句取 1 句）上挑最好的，再看其餘 4/5（測試組）的結果。
import argparse
import itertools
import json

ap = argparse.ArgumentParser()
ap.add_argument("--set", action="append", required=True, help="名稱=nbest檔=分數檔")
ap.add_argument("--counts", default="5,10,20")
ap.add_argument("--fixed", help="不調整，直接用這組參數（JSON：{\"n\":10,\"a\":1,\"b\":0.5,\"g\":0}）")
ap.add_argument("--show", type=int, default=0, help="列出幾個改對、改錯的例子")
ap.add_argument("--json", help="把結果寫成 JSON")
ap.add_argument("--unk-penalty", type=float, default=0, help="模型詞表沒有的字，每個扣幾分")
ap.add_argument("--dump", help="把每句的原結果與新結果寫成 TSV")
args = ap.parse_args()

EQ = [set("他她它牠"), set("台臺")]


def same(a, b):
    return len(a) == len(b) and all(x == y or any(x in g and y in g for g in EQ) for x, y in zip(a, b))


def load(nbest_path, score_path):
    groups = []
    with open(nbest_path, encoding="utf-8") as f:
        for line in f:
            p = line.rstrip("\n").split("\t")
            if p[0] == "S":
                groups.append({"expected": p[1], "production": p[2], "cands": []})
            else:
                groups[-1]["cands"].append((p[1], float(p[2]), float(p[3])))
    by = {}
    with open(score_path, encoding="utf-8") as f:
        for line in f:
            i, t, body, end, n, unk = line.rstrip("\n").split("\t")
            by.setdefault(int(i), {})[t] = (float(body), float(end), int(unk))
    result = []
    for gi in sorted(by):
        g = groups[gi]
        g["nn"] = by[gi]
        g["index"] = gi
        result.append(g)
    return result


def choose(g, n, a, b, gamma):
    cands = g["cands"][:n]
    texts = [c[0] for c in cands]
    if g["production"] not in texts:
        cands = cands + [c for c in g["cands"] if c[0] == g["production"]][:1]
    best, best_s = None, None
    for text, path, rw in cands:
        body, end, unk = g["nn"][text]
        s = rw + a * (path - rw) + b * (body + gamma * end - args.unk_penalty * unk)
        if best_s is None or s > best_s:
            best, best_s = text, s
    return best


def accuracy(groups, n, a, b, gamma):
    ok = sum(same(g["expected"], choose(g, n, a, b, gamma)) for g in groups)
    return ok


sets = {}
for spec in args.set:
    name, nb, sc = spec.split("=")
    sets[name] = load(nb, sc)

dev = [g for gs in sets.values() for g in gs if g["index"] % 5 == 0]
counts = [int(x) for x in args.counts.split(",")]
if args.fixed:
    p = json.loads(args.fixed)
    best = (p["n"], p["a"], p["b"], p["g"])
else:
    grid = itertools.product(counts, [0, 0.25, 0.5, 0.75, 1.0, 1.5],
                             [0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.7, 1.0, 1.5, 2.0], [0, 1])
    best, best_ok = None, -1
    for n, a, b, gamma in grid:
        if b == 0 and (a != 1 or gamma != 0):
            continue
        ok = accuracy(dev, n, a, b, gamma)
        if ok > best_ok:
            best, best_ok = (n, a, b, gamma), ok
    print(f"調整組 {len(dev)} 句，最好的參數：前 {best[0]} 名，α={best[1]}，β={best[2]}，γ={best[3]}，"
          f"全對 {best_ok}（{best_ok / len(dev):.2%}；原本 {accuracy(dev, best[0], 1, 0, 0) / len(dev):.2%}）")

n, a, b, gamma = best
report = {"params": {"n": n, "a": a, "b": b, "g": gamma}, "sets": {}}
for name, gs in sets.items():
    for part, sel in (("全部", gs), ("測試組", [g for g in gs if g["index"] % 5 != 0])):
        if not sel:
            continue
        base = [same(g["expected"], g["production"]) for g in sel]
        new = [same(g["expected"], choose(g, n, a, b, gamma)) for g in sel]
        fixed = sum(1 for x, y in zip(base, new) if not x and y)
        broken = sum(1 for x, y in zip(base, new) if x and not y)
        print(f"{name}（{part} {len(sel)} 句）：原本 {sum(base) / len(sel):.2%} → {sum(new) / len(sel):.2%}"
              f"（改對 {fixed}、改錯 {broken}；錯誤減少 {(fixed - broken) / max(1, len(sel) - sum(base)):.0%}）")
        report["sets"][f"{name}/{part}"] = {"n": len(sel), "base": sum(base), "new": sum(new),
                                            "fixed": fixed, "broken": broken}
    if args.show:
        fx = [g for g in gs if not same(g["expected"], g["production"])
              and same(g["expected"], choose(g, n, a, b, gamma))]
        br = [(g, choose(g, n, a, b, gamma)) for g in gs if same(g["expected"], g["production"])
              and not same(g["expected"], choose(g, n, a, b, gamma))]
        print(f"  改對的例子（原本→現在）：")
        for g in fx[: args.show]:
            print(f"    {g['production']} → {g['expected']}")
        print(f"  改錯的例子（原本→現在）：")
        for g, c in br[: args.show]:
            print(f"    {g['production']} → {c}")
if args.json:
    with open(args.json, "w", encoding="utf-8") as f:
        json.dump(report, f, ensure_ascii=False, indent=1)
if args.dump:
    with open(args.dump, "w", encoding="utf-8") as f:
        for name, gs in sets.items():
            for g in gs:
                f.write(f"{name}\t{g['index']}\t{g['expected']}\t{g['production']}\t{choose(g, n, a, b, gamma)}\n")
