# 訓練「注音直接轉國字」的模型。
# 用法：python -I train.py --root build/neural --out <輸出資料夾> [--cells 總格數] [--lr 學習率] [--layers 層數] ...
# 中斷後用同樣的參數再執行一次，會從最後一次存檔繼續。
import argparse
import math
import os
import re
import subprocess
import sys
import time

import numpy as np
import torch

sys.path.insert(0, __file__.rsplit("/", 1)[0])
from data import Dataset, Vocab, batches, prefetch
from evaluate import accuracy, predict, read_items, syllable_names
from model import Model, load, load_bert, save

p = argparse.ArgumentParser()
p.add_argument("--root", required=True)
p.add_argument("--out", required=True)
p.add_argument("--init", help="從這個模型檔開始（預設是 CKIP 的 BERT）")
p.add_argument("--layers", type=int, default=12)
p.add_argument("--hours", type=float, help="訓練幾小時，不含暫停與電腦睡眠；沒有風扇的電腦會降速，用時間才抓得準")
p.add_argument("--cells", type=float, default=380e6, help="沒有指定 --hours 時，總共訓練幾格（含前文與標點）")
p.add_argument("--budget", type=int, default=4096, help="每批幾格")
p.add_argument("--lr", type=float, default=1e-4)
p.add_argument("--warmup", type=float, default=0.02, help="學習率從 0 升到最高的比例")
p.add_argument("--wiki", type=float, default=0.45, help="維基的段落只用這個比例")
p.add_argument("--seed", type=int, default=1)
p.add_argument("--evaluate-every", type=float, default=1800, help="每幾秒評測並存檔")
p.add_argument("--battery", type=int, default=40, help="用電池且電量低於這個百分比時暫停")
a = p.parse_args()
os.makedirs(a.out, exist_ok=True)


def log(text):
    line = time.strftime("%m/%d %H:%M:%S ") + text
    print(line, flush=True)
    with open(f"{a.out}/log.txt", "a") as f:
        f.write(line + "\n")


def low_battery():
    """用電池而且電量不足時回傳百分比，否則 None。"""
    text = subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True).stdout
    m = re.search(r"(\d+)%", text)
    return int(m[1]) if "Battery Power" in text and m and int(m[1]) < a.battery else None


torch.manual_seed(a.seed)
vocab = Vocab(f"{a.root}/vocab.npz")
data = Dataset(f"{a.root}/data", vocab)
rng = np.random.default_rng(a.seed)
wiki = data.chunk_range("wiki")
order = np.concatenate([data.chunk_range("ptt"), wiki[rng.random(len(wiki)) < a.wiki], data.chunk_range("news")])
order = order[rng.permutation(len(order))]

device = "mps"
if a.init:
    model = load(a.init, vocab)
else:
    model = Model(vocab.size, vocab.syllables, torch.from_numpy(vocab.candidates), layers=a.layers)
    load_bert(model, f"{a.root}/ckip-bert/pytorch_model.bin", vocab.rows, vocab.prior)
model = model.to(device).train()
decay = [w for n, w in model.named_parameters() if w.ndim == 2 and "embed" not in n and "position" not in n]
other = [w for n, w in model.named_parameters() if not (w.ndim == 2 and "embed" not in n and "position" not in n)]
optimizer = torch.optim.AdamW([dict(params=decay, weight_decay=0.01), dict(params=other, weight_decay=0.0)],
                              lr=a.lr, betas=(0.9, 0.98), fused=True)

# 監看用的句子：各取一部分，和測試句沒有重複。
names = syllable_names(a.root)
dev = read_items(f"{a.root}/eval/dev.txt", vocab, names)
dev = {"PTT": dev[:8000][::4], "維基": dev[8000:][::4]}


def evaluate():
    model.eval()
    parts = [(name, *accuracy(items, predict(model, items, vocab, device))) for name, items in dev.items()]
    model.train()
    return "，".join(f"{name} 整句 {s:.1f}% 逐字 {c:.2f}%" for name, s, c in parts)


step = cells = first_block = 0
elapsed = 0.0  # 實際訓練的秒數
state_path = f"{a.out}/latest.pt"
if os.path.exists(state_path):
    d = torch.load(state_path, map_location="cpu", weights_only=True)
    model.load_state_dict(d["weights"])
    optimizer.load_state_dict(d["optimizer"])
    # 從下一個 block 開始：同一個 block 會產生一樣的批次，重看沒有幫助。
    step, cells, first_block, elapsed = d["step"], d["cells"], d["block"] + 1, d["elapsed"]
    log(f"從存檔繼續：第 {step} 步，{cells / 1e6:.1f} 百萬格")
    del d
else:
    log(f"開始：{vars(a)}，段落 {len(order):,}，參數 {sum(w.numel() for w in model.parameters()) / 1e6:.1f} 百萬")
    log("訓練前：" + evaluate())


def checkpoint(block):
    torch.save(dict(weights=model.state_dict(), optimizer=optimizer.state_dict(), step=step, cells=cells, block=block,
                    elapsed=elapsed), state_path + ".tmp")
    os.replace(state_path + ".tmp", state_path)


def progress():
    return elapsed / 3600 / a.hours if a.hours else cells / a.cells


def rate(progress):
    if progress < a.warmup:
        return progress / a.warmup
    x = (progress - a.warmup) / (1 - a.warmup)
    return 0.02 + 0.98 * 0.5 * (1 + math.cos(math.pi * min(x, 1)))


total = torch.zeros(3, device=device)
tick = time.monotonic()
last_log = last_eval = last_power = time.time()
logged_cells = cells
finished = False
while not finished:
    for block, x, syllable, target in prefetch(batches(data, order, a.budget, a.seed, first_block=first_block)):
        for g in optimizer.param_groups:
            g["lr"] = a.lr * rate(progress())
        x, syllable, target = (torch.from_numpy(v).to(device) for v in (x, syllable, target))
        with torch.autocast(device, dtype=torch.bfloat16):
            loss, right = model.loss(x, syllable, target)
        scored = (syllable > 0).sum()
        (loss.sum() / scored.clamp(min=1)).backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
        optimizer.step()
        optimizer.zero_grad(set_to_none=True)
        total += torch.stack([loss.detach().sum(), right.sum().float(), scored.float()])
        step += 1
        cells += x.numel()
        # 一步超過 5 秒表示電腦睡著或剛評測完，不算在內。
        elapsed += min(time.monotonic() - tick, 5)
        tick = time.monotonic()
        now = time.time()
        finished = progress() >= 1
        if step % 200 == 0 or finished:
            l, r, n = total.tolist()
            total.zero_()
            speed = (cells - logged_cells) / (now - last_log)
            left = a.hours * (1 - progress()) if a.hours else (a.cells - cells) / speed / 3600
            log(f"第 {step} 步 {100 * progress():.1f}% 損失 {l / n:.4f} 逐字 {100 * r / n:.2f}% 每秒 {speed:,.0f} 格，"
                f"累計 {cells / 1e6:.1f} 百萬格，還要 {left:.1f} 小時")
            last_log, logged_cells = now, cells
        if finished:
            break
        if now - last_eval > a.evaluate_every:
            checkpoint(block)
            log(f"評測（第 {step} 步）：" + evaluate())
            last_eval = last_log = time.time()
            logged_cells = cells
        if now - last_power > 60:
            last_power = now
            if (level := low_battery()) is not None:
                checkpoint(block)
                log(f"用電池而且只剩 {level}%，暫停訓練；接上電源後自動繼續。")
                while low_battery() is not None:
                    time.sleep(30)
                log("繼續訓練。")
                last_log = time.time()
    first_block = 0  # 段落用完了就從頭再來

model.eval()
save(model, f"{a.out}/model.pt")
log("完成：" + evaluate())
if os.path.exists(state_path):
    os.remove(state_path)
