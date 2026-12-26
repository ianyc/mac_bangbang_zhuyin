#!/bin/zsh
# 訓練「注音直接轉國字」的神經網路模型，匯出成輸入法用的 build/bangbang.nn，並和現有引擎合併評測（設計文件 5.5）。
# 之後執行 scripts/install.sh 就會一起安裝。
# 工作資料放在 build/neural/（不進 git）。下載、準備資料、訓練的結果已經存在就跳過；訓練中斷後再執行一次會接著跑。
# 會下載約 660 MB：PyPI 的 uv、PyTorch、numpy，GitHub 的 Python 3.12，Hugging Face 的 ckiplab/bert-base-chinese（GPL-3.0，只供自用）。
# 用法：scripts/train-neural.sh [訓練時數，預設 9] [名稱，預設 base]
set -euo pipefail
source "$(dirname "$0")/common.sh"
HOURS=${1:-9}
NAME=${2:-base}
N="$ROOT/build/neural"
PY="$N/env/venv/bin/python"
TOOL=.build/release/bangbang-tool
mkdir -p $N/env $N/ckip-bert $N/eval $N/runs
[[ -s $MODEL && -s build/heldout.txt && -s build/news-test.txt ]] || { echo "請先執行 scripts/build-model.sh"; exit 1; }

if [[ ! -x $PY ]]; then
    python3 -m venv $N/env/bootstrap
    $N/env/bootstrap/bin/pip install -q --disable-pip-version-check uv
    export UV_CACHE_DIR=$N/env/uvcache UV_PYTHON_INSTALL_DIR=$N/env/python
    $N/env/bootstrap/bin/uv venv -q --python 3.12 $N/env/venv
    $N/env/bootstrap/bin/uv pip install -q --python $PY torch numpy
    rm -rf $N/env/uvcache
fi
if [[ ! -s $N/ckip-bert/pytorch_model.bin ]]; then
    for f in config.json vocab.txt pytorch_model.bin; do
        curl -sSfL --retry 3 -o $N/ckip-bert/$f https://huggingface.co/ckiplab/bert-base-chinese/resolve/main/$f
    done
fi
swift build -c release --product bangbang-tool
if [[ ! -s $N/vocab.npz ]]; then
    $TOOL training-data --weights data/reading-weights.txt --out $N/data $CORPUS_FILES
    $TOOL training-data --weights data/reading-weights.txt --out $N/heldout --heldout $CORPUS_FILES
    $PY -I scripts/neural/make_dev.py $N/heldout build/heldout.txt $N/dev.txt
    for f in daily:Tests/eval/sentences.txt heldout:build/heldout.txt news:build/news-test.txt dev:$N/dev.txt; do
        $TOOL reading --file ${f#*:} > $N/eval/${f%%:*}.txt
    done
    $PY -I scripts/neural/overlap.py $N/data $N/eval/heldout.txt $N/eval/heldout.seen $N/eval/news.txt $N/eval/news.seen \
        $N/eval/daily.txt $N/eval/daily.seen $N/eval/dev.txt $N/eval/dev.seen
    $PY -I scripts/neural/prepare.py $N/data $N/ckip-bert $N/vocab.npz
fi
RUN=$N/runs/$NAME
[[ -s $RUN/model.pt ]] || caffeinate -is $PY -I scripts/neural/train.py --root $N --out $RUN --hours $HOURS --lr 1.5e-4
mkdir -p $RUN/scores
$PY -I scripts/neural/evaluate.py $N $RUN/model.pt --scores $RUN/scores $N/eval/{dev,daily,heldout,news}.txt

# 匯出，再用輸入法的 GPU 推論評測；同時核對結果和 PyTorch 相同。
$PY -I scripts/neural/export.py $N $RUN/model.pt $NEURAL_MODEL
$PY -I scripts/neural/contexts.py $N build/heldout.txt corpus/news/ey154.json build/news-test.txt
$TOOL reading --file $N/memory.txt > $N/eval/memory.txt
for t in dev daily heldout news; do
    echo "== $t"
    $TOOL merge $N/eval/$t.txt --model $NEURAL_MODEL --scores $RUN/scores/$t.scores --seen $N/eval/$t.seen --weights 0.5,1,2,4,1000
    if [[ -s $N/eval/$t.context ]]; then
        echo "-- 看得到前文"
        $TOOL merge $N/eval/$t.txt --model $NEURAL_MODEL --context $N/eval/$t.context --seen $N/eval/$t.seen
    fi
done
echo "== 整句正確率看不出來的情況：只打一個詞、其他讀音、成語（開發組）"
$TOOL words $N/eval/dev.txt --model $NEURAL_MODEL --context $N/eval/dev.context
echo "== 選字記憶：保留文章的連續段落、新聞前 6000 句"
$TOOL simulate $N/eval/memory.txt --model $NEURAL_MODEL --context $N/eval/memory.context
$TOOL simulate $N/eval/news.txt --model $NEURAL_MODEL --context $N/eval/news.context --limit 6000
echo "== 打字速度"
$TOOL typing $N/eval/news.txt --model $NEURAL_MODEL --context $N/eval/news.context
