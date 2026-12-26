# 用預訓練語言模型替 bangbang-tool nbest 的候選句打分數。
# 輸出 TSV：句子編號、候選文字、模型的 log 機率（不含句尾）、句尾記號的 log 機率、記號數、含未知字的記號數。
import argparse
import sys
import time

import torch
from transformers import AutoModelForCausalLM, AutoTokenizer, BertTokenizerFast

MODELS = {"ckip": "ckiplab/gpt2-base-chinese", "qwen": "Qwen/Qwen2.5-0.5B"}

ap = argparse.ArgumentParser()
ap.add_argument("--model", choices=MODELS, required=True)
ap.add_argument("--input", required=True)
ap.add_argument("--output", required=True)
ap.add_argument("--count", type=int, default=20, help="每句最多取前幾名（原本的結果一定會算）")
ap.add_argument("--limit", type=int, default=0, help="只算前幾句（0＝全部）")
ap.add_argument("--batch", type=int, default=64)
ap.add_argument("--device", default="mps")
ap.add_argument("--dtype", default="float32")
args = ap.parse_args()

# 讀候選句
groups = []
with open(args.input, encoding="utf-8") as f:
    for line in f:
        p = line.rstrip("\n").split("\t")
        if p[0] == "S":
            groups.append((p[1], p[2], []))
        else:
            groups[-1][2].append(p[1])
if args.limit:
    groups = groups[: args.limit]
items = []  # (句子編號, 文字)
for i, (expected, production, cands) in enumerate(groups):
    texts = cands[: args.count]
    if production not in texts:
        texts.append(production)
    items.extend((i, t) for t in texts)
print(f"{len(groups)} 句，{len(items)} 個候選", file=sys.stderr)

repo = MODELS[args.model]
dtype = getattr(torch, args.dtype)
if args.model == "ckip":
    tok = BertTokenizerFast.from_pretrained(repo)
    start_id, end_id, unk_id = tok.cls_token_id, tok.sep_token_id, tok.unk_token_id

    def encode(text):
        return tok.encode(text, add_special_tokens=False)
else:
    tok = AutoTokenizer.from_pretrained(repo)
    start_id = end_id = tok.convert_tokens_to_ids("<|endoftext|>")
    unk_id = -1

    def encode(text):
        return tok.encode(text, add_special_tokens=False)

model = AutoModelForCausalLM.from_pretrained(repo, dtype=dtype).to(args.device).eval()
pad_id = 0

encoded = [encode(t) for _, t in items]
# 依長度排序後分批，減少補齊的浪費
order = sorted(range(len(items)), key=lambda k: len(encoded[k]))
results = [None] * len(items)
t0 = time.time()
done = 0
with torch.inference_mode():
    for b in range(0, len(order), args.batch):
        idx = order[b: b + args.batch]
        seqs = [[start_id] + encoded[k] + [end_id] for k in idx]
        width = max(len(s) for s in seqs)
        ids = torch.full((len(seqs), width), pad_id, dtype=torch.long)
        mask = torch.zeros((len(seqs), width), dtype=torch.long)
        for r, s in enumerate(seqs):
            ids[r, : len(s)] = torch.tensor(s)
            mask[r, : len(s)] = 1
        ids, mask = ids.to(args.device), mask.to(args.device)
        logits = model(input_ids=ids, attention_mask=mask).logits.float()
        logp = torch.log_softmax(logits[:, :-1], dim=-1)
        target = ids[:, 1:]
        tlp = logp.gather(-1, target.unsqueeze(-1)).squeeze(-1).cpu()
        for r, k in enumerate(idx):
            n = len(encoded[k])
            body = float(tlp[r, :n].sum())
            end = float(tlp[r, n])
            unk = sum(1 for x in encoded[k] if x == unk_id)
            results[k] = (body, end, n, unk)
        done += len(idx)
        if (b // args.batch) % 200 == 0:
            el = time.time() - t0
            print(f"  {done}/{len(items)}，{el:.0f} 秒，每秒 {done / max(el, 1e-9):.0f} 個", file=sys.stderr)

with open(args.output, "w", encoding="utf-8") as f:
    for (i, t), (body, end, n, unk) in zip(items, results):
        f.write(f"{i}\t{t}\t{body:.4f}\t{end:.4f}\t{n}\t{unk}\n")
el = time.time() - t0
print(f"完成：{len(items)} 個候選，{el:.1f} 秒（每秒 {len(items) / el:.0f} 個）", file=sys.stderr)
