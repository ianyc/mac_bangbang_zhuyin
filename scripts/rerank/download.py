# 下載實驗用的兩個模型（只拿需要的檔案）。HF_HOME 由呼叫端設定。
from huggingface_hub import snapshot_download

MODELS = {
    "ckiplab/gpt2-base-chinese": ["config.json", "pytorch_model.bin", "special_tokens_map.json",
                                  "tokenizer_config.json", "vocab.txt"],
    "Qwen/Qwen2.5-0.5B": ["config.json", "generation_config.json", "model.safetensors", "tokenizer.json",
                          "tokenizer_config.json", "vocab.json", "merges.txt"],
}

for repo, files in MODELS.items():
    path = snapshot_download(repo, allow_patterns=files)
    print(repo, "→", path)
