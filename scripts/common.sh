# 各腳本共用的設定。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# 系統的開發工具若指向 Command Line Tools，改用 Xcode（測試需要 XCTest）。
if [[ -d /Applications/Xcode.app ]] && [[ "$(xcode-select -p 2>/dev/null)" == *CommandLineTools* ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

APP_NAME=BangbangZhuyin
APP="$ROOT/build/$APP_NAME.app"
INSTALL_DIR="$HOME/Library/Input Methods"
# 0.3.0 起模型檔改為可直接對應記憶體的第 3 版格式；舊版（v0.2.1）用的 build/bangbang.lm 保留不動。
MODEL="$ROOT/build/bangbang-v3.lm"
# 神經網路模型（scripts/train-neural.sh 產生，只供自用）。不放進 App，才不會跟著打包進 DMG；沒有它也能打字。
NEURAL_MODEL="$ROOT/build/bangbang.nn"
NEURAL_INSTALLED="$HOME/Library/Application Support/$APP_NAME/bangbang.nn"
CORPUS_FILES=(corpus/ptt/ppt_pretrain.json corpus/wiki/wiki_0.json corpus/wiki/wiki_1.json corpus/wiki/wiki_2.json corpus/wiki/wiki_3.json corpus/news/ey-train.json)
