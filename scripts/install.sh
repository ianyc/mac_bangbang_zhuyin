#!/bin/zsh
# 建置並安裝到 ~/Library/Input Methods，取代正在執行的舊版。
set -euo pipefail
source "$(dirname "$0")/common.sh"

scripts/build.sh
if [[ -s $NEURAL_MODEL ]]; then
    # 先複製成暫存檔再改名：執行中的輸入法正在讀的舊檔不受影響。-c 在 APFS 上不會多佔硬碟空間。
    mkdir -p "${NEURAL_INSTALLED:h}"
    cp -c "$NEURAL_MODEL" "$NEURAL_INSTALLED.new"
    mv -f "$NEURAL_INSTALLED.new" "$NEURAL_INSTALLED"
    rm -f "$NEURAL_INSTALLED.loading"  # 載入時當掉的記號（見 LiveModel）：重新安裝就再試
    echo "已安裝神經網路模型：$NEURAL_INSTALLED"
fi
mkdir -p "$INSTALL_DIR"
# 結束舊版程式；下次切到棒棒注音時，系統會自動啟動新版。
pkill -x $APP_NAME || true
rm -rf "$INSTALL_DIR/$APP_NAME.app"
cp -R "$APP" "$INSTALL_DIR/"
.build/release/bangbang-tool register "$INSTALL_DIR/$APP_NAME.app"
echo "已安裝到 $INSTALL_DIR/$APP_NAME.app"
echo "第一次安裝：到「系統設定 → 鍵盤 → 輸入方式 → 編輯… → ＋」，在「繁體中文」裡加入「棒棒注音」。"
