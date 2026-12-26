# 把訓練好的模型轉成輸入法用的模型檔（半精度，可以直接 mmap 給 GPU 用）。
# 格式見 Sources/BangbangNeural/ModelFile.swift，兩邊要一起改。
# 用法：python -I export.py <根目錄 build/neural> <模型檔 model.pt> <輸出檔>
import os
import sys
import numpy as np
import torch

sys.path.insert(0, __file__.rsplit("/", 1)[0])
from data import Vocab

MAGIC, VERSION = 0x4E4E_4242, 1  # "BBNN"
PAGE = 16384                     # Apple 晶片的記憶體分頁；GPU 要從分頁開頭讀


def main():
    root, checkpoint, out = sys.argv[1:4]
    vocab = Vocab(f"{root}/vocab.npz")
    d = torch.load(checkpoint, map_location="cpu", weights_only=True)
    c, w = d["config"], d["weights"]
    assert c["chars"] == vocab.size and c["syllables"] == vocab.syllables

    ids, starts = [], [0, 0]
    for row in vocab.candidates[1:]:
        ids.append(np.flatnonzero(row))
        starts.append(starts[-1] + len(ids[-1]))
    ids = np.concatenate(ids)

    half = lambda name: w[name].half().numpy()
    turned = lambda name: w[name].half().t().contiguous().numpy()  # torch 是 [輸出, 輸入]，GPU 用 [輸入, 輸出]
    sections = [
        vocab.char_id.astype(np.uint16),
        np.array([ord(s) if len(s) == 1 else 0 for s in vocab.table], np.uint32),
        vocab.codes.astype(np.uint16),
        np.array(starts, np.uint32),
        ids.astype(np.uint32),
        w["bias"].float().numpy(),
        half("embed.weight"),
        w["position.weight"].float().numpy(),
        half("norm.weight"), half("norm.bias"),
    ]
    for i in range(c["layers"]):
        p = f"layers.{i}."
        for name in ("qkv", "out"):
            sections += [turned(p + name + ".weight"), half(p + name + ".bias")]
        sections += [half(p + "norm1.weight"), half(p + "norm1.bias")]
        for name in ("ff1", "ff2"):
            sections += [turned(p + name + ".weight"), half(p + name + ".bias")]
        sections += [half(p + "norm2.weight"), half(p + "norm2.bias")]
    sections += [turned("head.weight"), half("head.bias"), half("head_norm.weight"), half("head_norm.bias")]
    for s in sections:
        assert np.isfinite(s).all() if s.dtype.kind == "f" else True

    pages = 1 + sum((s.nbytes + PAGE - 1) // PAGE for s in sections)
    header = np.array([MAGIC, VERSION, c["chars"], vocab.first_output, c["syllables"], c["hidden"], c["layers"], c["heads"],
                       c["ff"], c["positions"], len(ids), pages], np.uint32)
    # 先寫暫存檔再取代：正在使用舊檔的輸入法不會讀到寫一半的內容。
    with open(out + ".tmp", "wb") as f:
        for s in [header, *sections]:
            data = np.ascontiguousarray(s).tobytes()
            f.write(data + b"\0" * (-len(data) % PAGE))
        assert f.tell() == pages * PAGE
    os.replace(out + ".tmp", out)
    print(f"已寫入 {out}（{pages * PAGE / 1e6:.0f} MB，{len(sections)} 個表格）")


if __name__ == "__main__":
    main()
