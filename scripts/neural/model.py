# 注音直接轉國字的模型：BERT 編碼器，每個位置只在「有這個讀音的字」裡選。
#
# 輸入的每一格是下列其中一種，共用同一張向量表：
#   - 已知的字元（前文、手動選過的字、標點）：編號 0 ..< 字數
#   - 注音音節：編號 字數 + 音節編號
# 輸出層和輸入的字向量共用（同 BERT）。
import math
import torch
import torch.nn.functional as F
from torch import nn


class Layer(nn.Module):
    """BERT 的一層（先算再正規化）。"""

    def __init__(self, hidden, heads, ff):
        super().__init__()
        self.heads = heads
        self.qkv = nn.Linear(hidden, 3 * hidden)
        self.out = nn.Linear(hidden, hidden)
        self.norm1 = nn.LayerNorm(hidden, eps=1e-12)
        self.ff1 = nn.Linear(hidden, ff)
        self.ff2 = nn.Linear(ff, hidden)
        self.norm2 = nn.LayerNorm(hidden, eps=1e-12)

    def forward(self, x):
        b, n, d = x.shape
        q, k, v = self.qkv(x).view(b, n, 3, self.heads, d // self.heads).permute(2, 0, 3, 1, 4).unbind(0)
        a = F.scaled_dot_product_attention(q, k, v).transpose(1, 2).reshape(b, n, d)
        x = self.norm1(x + self.out(a))
        return self.norm2(x + self.ff2(F.gelu(self.ff1(x))))


class Model(nn.Module):
    def __init__(self, chars, syllables, candidates, hidden=768, layers=12, heads=12, ff=3072, positions=64):
        """candidates：[音節數 + 1, 字數] 的布林表，第 0 列（不是音節）不會用到。"""
        super().__init__()
        self.chars = chars
        self.config = dict(chars=chars, syllables=syllables, hidden=hidden, layers=layers, heads=heads, ff=ff, positions=positions)
        self.embed = nn.Embedding(chars + syllables + 1, hidden)
        self.position = nn.Embedding(positions, hidden)
        self.norm = nn.LayerNorm(hidden, eps=1e-12)
        self.layers = nn.ModuleList(Layer(hidden, heads, ff) for _ in range(layers))
        self.head = nn.Linear(hidden, hidden)
        self.head_norm = nn.LayerNorm(hidden, eps=1e-12)
        self.bias = nn.Parameter(torch.zeros(chars))
        self.register_buffer("blocked", ~candidates, persistent=False)

    def encode(self, x):
        h = self.norm(self.embed(x) + self.position.weight[: x.shape[1]])
        for layer in self.layers:
            h = layer(h)
        return h

    def scores(self, h):
        """每個位置對每個字的分數（還沒限制讀音）。"""
        h = self.head_norm(F.gelu(self.head(h)))
        # 最後的分數用單精度算：半精度在 16 以上的刻度只有 0.125。
        with torch.autocast(h.device.type, enabled=False):
            return h.float() @ self.embed.weight[: self.chars].float().t() + self.bias.float()

    def loss(self, x, syllable, target):
        """syllable 是 0 的位置（已知的字、標點）不計分。回傳每格的損失與答對與否，不計分的格是 0。"""
        keep = syllable.view(-1)
        s = self.scores(self.encode(x)).view(-1, self.chars)
        blocked = self.blocked[keep]
        blocked = blocked & (keep > 0).unsqueeze(1)
        s = s.masked_fill(blocked, -1e9)
        y = target.view(-1)
        loss = F.cross_entropy(s, y, reduction="none") * (keep > 0)
        right = (s.argmax(1) == y) & (keep > 0)
        return loss, right

    @torch.no_grad()
    def log_probs(self, x, syllable):
        """每個位置在候選字裡的對數機率，[批, 長度, 字數]；不是候選字的是 -1e9。"""
        s = self.scores(self.encode(x))
        return F.log_softmax(s.masked_fill(self.blocked[syllable], -1e9), -1)


def save(model, path):
    torch.save(dict(config=model.config, weights={k: v.detach().cpu() for k, v in model.state_dict().items()}), path)


def load(path, vocab, device="cpu"):
    """讀取 save 存的模型。"""
    d = torch.load(path, map_location="cpu", weights_only=True)
    model = Model(candidates=torch.from_numpy(vocab.candidates), **d["config"])
    model.load_state_dict(d["weights"])
    return model.to(device).eval()


def load_bert(model, path, rows, prior):
    """把 BERT 的權重放進來。
    rows：每個字在 BERT 字表的列號，沒有的是 -1。prior：[音節數 + 1, 字數]，每個音節念成各個字的比例。"""
    w = torch.load(path, map_location="cpu", weights_only=True, mmap=True)
    get = lambda name: w[name].float()
    words = get("bert.embeddings.word_embeddings.weight")
    bias = get("cls.predictions.bias")
    rows = torch.as_tensor(rows).long()
    known = rows >= 0
    with torch.no_grad():
        table = torch.zeros(model.chars, words.shape[1])
        table[known] = words[rows[known]]
        table[~known] = words[rows[known]].mean(0) + 0.3 * words.std() * torch.randn(int((~known).sum()), words.shape[1])
        model.embed.weight[: model.chars] = table
        # 音節的向量：念這個音的字的加權平均。
        model.embed.weight[model.chars:] = torch.as_tensor(prior).float() @ table
        model.position.weight.copy_((get("bert.embeddings.position_embeddings.weight")[: model.position.num_embeddings]
                                     + get("bert.embeddings.token_type_embeddings.weight")[0]))
        model.bias[known] = bias[rows[known]]
        model.bias[~known] = bias[rows[known]].min()

        def norm(m, name):
            for ours, theirs in (("weight", ("weight", "gamma")), ("bias", ("bias", "beta"))):
                key = next(f"{name}.{t}" for t in theirs if f"{name}.{t}" in w)
                getattr(m, ours).copy_(get(key))

        def linear(m, name):
            m.weight.copy_(get(name + ".weight"))
            m.bias.copy_(get(name + ".bias"))

        norm(model.norm, "bert.embeddings.LayerNorm")
        total = 1 + max(int(k.split(".")[3]) for k in w if k.startswith("bert.encoder.layer."))
        # 層數比較少時平均挑選（例如 6 層取第 1、3、5…層）。
        picks = [round((i + 1) * total / len(model.layers)) - 1 for i in range(len(model.layers))]
        for layer, i in zip(model.layers, picks):
            p = f"bert.encoder.layer.{i}."
            for part in ("weight", "bias"):
                getattr(layer.qkv, part).copy_(torch.cat([get(p + f"attention.self.{n}.{part}") for n in ("query", "key", "value")]))
            linear(layer.out, p + "attention.output.dense")
            norm(layer.norm1, p + "attention.output.LayerNorm")
            linear(layer.ff1, p + "intermediate.dense")
            linear(layer.ff2, p + "output.dense")
            norm(layer.norm2, p + "output.LayerNorm")
        linear(model.head, "cls.predictions.transform.dense")
        norm(model.head_norm, "cls.predictions.transform.LayerNorm")
    return picks
