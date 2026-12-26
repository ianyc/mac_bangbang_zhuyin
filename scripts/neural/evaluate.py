# 用「句子 | 注音」格式的測試檔（bangbang-tool reading --file 產生）評測模型本身的正確率，
# 或輸出每個位置的分數，給 bangbang-tool 和現有引擎合併。
# 用法：python -I evaluate.py <根目錄 build/neural> <模型檔> [--scores <輸出資料夾>] <測試檔> ...
import sys
import numpy as np
import torch

sys.path.insert(0, __file__.rsplit("/", 1)[0])
from data import Vocab
from model import load

# 選哪個都不算錯的字，同 Evaluator.equivalent。
SAME = str.maketrans("她它牠臺", "他他他台")


def syllable_names(root):
    return {l.split("\t")[1]: int(l.split("\t")[0]) for l in open(f"{root}/data/lexicon.tsv", encoding="utf-8")}


def read_items(path, vocab, names):
    items = []
    for line in open(path, encoding="utf-8"):
        if "|" in line:
            text, reading = (p.strip() for p in line.split("|"))
            items.append((text, np.array([vocab.syllable_id[names[r]] for r in reading.split()], np.int64)))
    return items


def predict(model, items, vocab, device, budget=8192, top=0, dtype=torch.bfloat16):
    """每句的（最可能的字, 每個位置的前 top 名（字編號, 對數機率））。"""
    by_length = {}
    for i, (_, s) in enumerate(items):
        by_length.setdefault(len(s), []).append(i)
    result = [None] * len(items)
    for n, indices in sorted(by_length.items()):
        count = max(budget // (n + 2), 1)
        for k in range(0, len(indices), count):
            part = indices[k:k + count]
            s = np.stack([items[i][1] for i in part])
            x = np.concatenate([np.full((len(part), 1), vocab.cls), vocab.size + s, np.full((len(part), 1), vocab.sep)], 1)
            pad = np.zeros((len(part), 1), np.int64)
            full = torch.from_numpy(np.concatenate([pad, s, pad], 1)).to(device)
            with torch.no_grad(), torch.autocast(device, dtype=dtype, enabled=dtype is not None):
                p = model.log_probs(torch.from_numpy(x).to(device), full)[:, 1:-1]
            values, ids = p.topk(max(top, 1), dim=-1)
            values, ids = values.float().cpu().numpy(), ids.cpu().numpy()
            for row, i in enumerate(part):
                result[i] = ("".join(vocab.table[c] for c in ids[row, :, 0]), ids[row], values[row])
    return result


def accuracy(items, predictions, mask=None):
    """（整句全對, 逐字正確率），以百分比表示。"""
    exact = chars = right = count = 0
    for i, ((text, _), p) in enumerate(zip(items, predictions)):
        if mask is not None and not mask[i]:
            continue
        a, b = text.translate(SAME), p[0].translate(SAME)
        same = sum(x == y for x, y in zip(a, b))
        exact += same == len(a)
        right += same
        chars += len(a)
        count += 1
    return 100 * exact / max(count, 1), 100 * right / max(chars, 1)


def main():
    args = sys.argv[1:]
    scores = None
    if "--scores" in args:
        i = args.index("--scores")
        scores = args[i + 1]
        del args[i:i + 2]
    root, checkpoint, *files = args
    device = "mps" if torch.backends.mps.is_available() else "cpu"
    vocab = Vocab(f"{root}/vocab.npz")
    names = syllable_names(root)
    model = load(checkpoint, vocab, device)
    for path in files:
        items = read_items(path, vocab, names)
        result = predict(model, items, vocab, device, top=24 if scores else 0)
        s, c = accuracy(items, result)
        print(f"{path}：{len(items)} 句，只用模型：整句 {s:.2f}%，逐字 {c:.2f}%", flush=True)
        if scores:
            # 格式見 Evaluator.ScoreFile。
            k = result[0][1].shape[1]
            code = np.array([ord(c) if len(c) == 1 else 0 for c in vocab.table], np.uint32)
            record = np.concatenate([np.concatenate([code[ids], values.astype(np.float32).view(np.uint32)], 1) for _, ids, values in result])
            with open(f"{scores}/{path.rsplit('/', 1)[-1].replace('.txt', '.scores')}", "wb") as f:
                f.write(np.uint32(k).tobytes() + record.astype(np.uint32).tobytes())


if __name__ == "__main__":
    main()
