# 模擬輸入法裡的用法：一句的前 10 名一次送進模型打分數，量每句要等多久。
import argparse
import statistics
import time

import torch
from transformers import AutoModelForCausalLM, AutoTokenizer, BertTokenizerFast

ap = argparse.ArgumentParser()
ap.add_argument("--input", required=True)
ap.add_argument("--sentences", type=int, default=60)
ap.add_argument("--threads", type=int, default=0)
args = ap.parse_args()

groups = []
with open(args.input, encoding="utf-8") as f:
    for line in f:
        p = line.rstrip("\n").split("\t")
        if p[0] == "S":
            groups.append([])
        elif len(groups[-1]) < 10:
            groups[-1].append(p[1])
# 取 8 字以上的句子，比較接近打一句話的長度
groups = [g for g in groups if len(g[0]) >= 8][: args.sentences]
print(f"{len(groups)} 句，平均 {statistics.mean(len(g[0]) for g in groups):.1f} 字，每句 10 個候選")
if args.threads:
    torch.set_num_threads(args.threads)

for name, repo, device, dtype in [("CKIP GPT-2", "ckiplab/gpt2-base-chinese", "mps", torch.float16),
                                  ("CKIP GPT-2", "ckiplab/gpt2-base-chinese", "cpu", torch.float32),
                                  ("Qwen2.5-0.5B", "Qwen/Qwen2.5-0.5B", "mps", torch.float32),
                                  ("Qwen2.5-0.5B", "Qwen/Qwen2.5-0.5B", "cpu", torch.float32)]:
    if "ckip" in repo:
        tok = BertTokenizerFast.from_pretrained(repo)
        start = [tok.cls_token_id]
    else:
        tok = AutoTokenizer.from_pretrained(repo)
        start = [tok.convert_tokens_to_ids("<|endoftext|>")]
    model = AutoModelForCausalLM.from_pretrained(repo, dtype=dtype).to(device).eval()
    params = sum(p.numel() for p in model.parameters())

    def run(cands):
        seqs = [start + tok.encode(t, add_special_tokens=False) for t in cands]
        width = max(len(s) for s in seqs)
        ids = torch.zeros((len(seqs), width), dtype=torch.long)
        mask = torch.zeros((len(seqs), width), dtype=torch.long)
        for r, s in enumerate(seqs):
            ids[r, : len(s)] = torch.tensor(s)
            mask[r, : len(s)] = 1
        with torch.inference_mode():
            logits = model(input_ids=ids.to(device), attention_mask=mask.to(device)).logits.float()
            lp = torch.log_softmax(logits[:, :-1], -1).gather(-1, ids[:, 1:].to(device).unsqueeze(-1))
            out = lp.squeeze(-1).cpu()
        return out

    for g in groups[:5]:
        run(g)  # 暖機
    times = []
    for g in groups:
        t = time.perf_counter()
        run(g)
        times.append((time.perf_counter() - t) * 1000)
    times.sort()
    print(f"{name}（{device}，{str(dtype).replace('torch.', '')}，{params / 1e6:.0f}M 參數，權重約 "
          f"{params * (2 if dtype == torch.float16 else 4) / 1e6:.0f} MB）：每句中位數 {statistics.median(times):.1f} 毫秒，"
          f"九成在 {times[int(len(times) * 0.9)]:.1f} 毫秒內")
    del model
    if device == "mps":
        torch.mps.empty_cache()
