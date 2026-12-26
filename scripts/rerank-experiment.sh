#!/bin/zsh
# 外部語言模型重新評分的實驗（設計文件 5.4）：三組評測的前幾名整句，交給預訓練模型重新評分，
# 看整句正確率能改善多少，最後量每句要等多久。只做量測，不會改到輸入法。
#
# 用法：scripts/rerank-experiment.sh <工作資料夾>
#   工作資料夾放 Python 環境與模型（約 3 GB），請放在 repo 外面。第一次執行要上網下載：
#   uv、Python 3.12、PyTorch、transformers（PyPI）；ckiplab/gpt2-base-chinese、Qwen/Qwen2.5-0.5B（Hugging Face）。
#   在 M5 上全部跑完約 1 小時（大多是 Qwen 打分數）。
set -euo pipefail
W=${1:?用法：scripts/rerank-experiment.sh <工作資料夾>}
W=${W:A}
source "$(dirname "$0")/common.sh"
R="$ROOT/scripts/rerank"
mkdir -p "$W"/{nbest,scores,results}
export UV_CACHE_DIR="$W/uvcache" UV_PYTHON_INSTALL_DIR="$W/python" HF_HOME="$W/hf" HF_HUB_DISABLE_TELEMETRY=1

if [[ ! -x "$W/venv/bin/python" ]]; then
    python3 -m venv "$W/bootstrap"
    "$W/bootstrap/bin/pip" install -q --disable-pip-version-check uv
    "$W/bootstrap/bin/uv" venv -q --python 3.12 "$W/venv"
    "$W/bootstrap/bin/uv" pip install -q --python "$W/venv/bin/python" torch transformers
fi
PY=("$W/venv/bin/python" -I)
$PY "$R/download.py"
export HF_HUB_OFFLINE=1

swift build -c release --product bangbang-tool
T=.build/release/bangbang-tool
$T nbest --lm "$MODEL" Tests/eval/sentences.txt --count 20 > "$W/nbest/daily.tsv"
$T nbest --lm "$MODEL" build/heldout.txt --count 20 > "$W/nbest/heldout.tsv"
$T nbest --lm "$MODEL" build/news-test.txt --count 20 > "$W/nbest/news.tsv" 2>/dev/null

# CKIP 用半精度（和單精度只差 0.03 以內）取前 20 名；Qwen 在 Apple GPU 上半精度誤差大，用單精度取前 10 名。
for s in daily heldout news; do
    $PY "$R/rescore.py" --model ckip --dtype float16 --batch 256 --count 20 --input "$W/nbest/$s.tsv" --output "$W/scores/ckip-$s.tsv"
    $PY "$R/rescore.py" --model qwen --dtype float32 --batch 64 --count 10 --input "$W/nbest/$s.tsv" --output "$W/scores/qwen-$s.tsv"
done
for m in ckip qwen; do
    echo "== $m"
    extra=(--counts 5,10)
    [[ $m == ckip ]] && extra=(--counts 10,20 --unk-penalty 7)
    $PY "$R/analyze.py" $extra --set 日常="$W/nbest/daily.tsv"="$W/scores/$m-daily.tsv" \
        --set 保留句="$W/nbest/heldout.tsv"="$W/scores/$m-heldout.tsv" \
        --set 新聞="$W/nbest/news.tsv"="$W/scores/$m-news.tsv" \
        --json "$W/results/$m.json" --dump "$W/results/$m-choices.tsv"
done
echo "== 每句要等多久"
$PY "$R/latency.py" --input "$W/nbest/news.tsv"
