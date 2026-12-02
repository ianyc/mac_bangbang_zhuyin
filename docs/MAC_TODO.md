# Mac 版待辦：比照 Windows 版的調整，以及重建模型

> 這份是給 Mac 版的 Claude Code 讀的工作說明（2026-11-23 建立，2026-12-02 加上第 3、4 項）。
> 第 1、2 項 Mac 版已完成（2026-11-26，見完成紀錄）。第 3 項 Windows 版已經改好，Mac 版照同樣的規格改。Windows 版的程式在 `windows/` 資料夾，可以當作參考實作。
> 第 4 項是建模型的修正，只能在 Mac 上做（語料與 `build-lm` 都在 Mac），建好的模型檔再複製到 Windows。
> 每一項改完之後，請在該項標題後面寫上完成日期；全部完成就刪掉這份檔案。

## 背景

使用者在 Windows 上比照 Windows 11 的微軟注音，調整了幾個地方，其中兩項決定 Mac 版也一起改：

1. 標點符號的按法（全形標點改用 Control，Shift＋標點變成半形）
2. 拼注音時按 Backspace，刪掉最靠近游標的注音

Windows 版其他的調整是 Windows 專屬的，**Mac 版不用改**：

- 候選窗改成微軟注音的樣子
- 組字區上限 30 格
- 單按 Shift 切換中英時不送出組字區
- 工作列圖示

---

## 1. 標點符號改成微軟注音的按法（Mac 版 2026-11-26 完成，用 ⌥ 不用 ⌃，見完成紀錄）

### 規格

**全形標點**：按著 Control（⌃）打。打出後和現在的全形標點一樣先進組字區，按 Enter 才送出；按 ↓ 有符號候選。

| 按鍵 | 打出 | 按 ↓ 的候選（依序） |
|---|---|---|
| ⌃ + , | ， | ， 、 , ＜ < 〈 《 |
| ⌃ + . | 。 | 。 . ． ＞ > 〉 》 |
| ⌃ + ; | ； | ； ： : ; |
| ⌃ + ' | 、 | 、 ' ； ＂ " “ ” ‘ ’ |
| ⌃ + [ | 【 | 【 「 『 [ { ［ ｛ 〔 |
| ⌃ + ] | 】 | 】 」 』 ] } ］ ｝ 〕 |

使用者指定的只有：「，」的第二個候選是「、」；「【」之後依序是「「」「『」；「】」之後依序是「」」「』」。其他順序沒有要求。

**半形符號**：沒有候選字。沒有組字時直接送出；組字中按的話，和 Shift＋字母一樣放進組字區，跟著句子一起送出。

| 按鍵 | 打出 | 原本（Mac 版現在） |
|---|---|---|
| Shift + , | < | ， |
| Shift + . | > | 。 |
| Shift + / | ? | ？ |
| Shift + ; | : | ： |
| Shift + ' | " | ； |
| Shift + 1 | ! | ！ |
| Shift + 9 | ( | （ |
| Shift + 0 | ) | ） |
| Shift + ` | ~ | ～ |
| ' | ' | 、 |
| [ | [ | 「 |
| ] | ] | 」 |

**不變**：` = \ 是半形；Shift + 2～8 是 @ # $ % ^ & *；Shift + - 是 _；Shift + = 是 +；Shift + \ 是 |；Shift + [ ] 是全形的『』。

### 要改的地方

- `Sources/BangbangEngine/InputSession.swift`
  - `Punctuation.unshifted`、`Punctuation.shifted`：換成上表的新對應。
  - 新增 `Punctuation.control`：`,` → ，、`.` → 。、`;` → ；、`'` → 、、`[` → 【、`]` → 】。
  - `Punctuation.groups`：
    - 「，」那一組改成 `["，", "、", ",", "＜", "<", "〈", "《"]`。
    - 左括號那一組改成 `["【", "「", "『", "[", "{", "［", "｛", "〔"]`。
    - 右括號那一組改成 `["】", "」", "』", "]", "}", "］", "｝", "〕"]`。
  - `Punctuation.alternatives(for:)`：先找「以這個符號開頭」的那一組，沒有才找第一個含有它的組。因為「、」現在也出現在「，」那一組，但「、」要用它自己那一組。
  - `KeyEvent` 要能表示 Control，例如加一個 `case control(Character)`。
    - `handle` 收到時，查 `Punctuation.control`，查得到就 `insertLiteral`，查不到就交還（handled: false）。
    - 判斷會不會處理某個鍵的地方（如果有，像 Windows 版的 `wouldHandle`）也要同步。
- `Sources/BangbangZhuyin/InputController.swift` 的 `handle(_:client:)`
  - 現在只要有 Command／Control／Option 就 `return false`。
  - 改成：只按著 Control（沒有 Command、Option、Shift）＋上面六個鍵時，交給 session 處理；其他組合鍵照舊交還給 App。
  - 開著 Caps Lock（直接打英文）時，現在一律 `return false`。Windows 版是不分中英模式都打得出全形標點。Mac 版有兩種做法，請先問使用者選哪一種：
    - Caps Lock 時按 ⌃＋標點，直接送出全形標點（`insertText`，不進組字區、沒有候選）。
    - 比照 Windows 版，先進組字區。
- `Sources/BangbangZhuyin/KeyMapping.swift`：`keyEvent(from:)` 用 keyCode 判斷是哪個實體按鍵。按著 Control 時 `event.characters` 可能是控制字元，所以一樣要用 keyCode 判斷。

### 要注意的地方（請和使用者確認）

- 在「終端機」裡，⌃[ 等於 Esc，用 vim 的人常用。輸入法啟用時，這個鍵會被吃掉變成「【」。
- ⌃, ⌃. 等鍵在某些 App 有自己的快捷鍵，也會被蓋過。Windows 版使用者接受了這個取捨。

### 測試（`Tests/BangbangEngineTests/BangbangEngineTests.swift`）

這幾個測試是照舊按法寫的，要改：

- `testFullWidthPunctuationEntersComposition`：Shift+, 改成 ⌃+,，並把 `'`、`[` 改成 ⌃+'、⌃+[。預期送出「，。、【」之類（照新按法調整）。
- `testSymbolCandidates`：改用 ⌃+; 打出「；」，候選是 `["；", "：", ":", ";"]`。
- `testSymbolCandidatesInsideSentence`：句中的全形逗號改用 ⌃+,。

`testBracketPairChangesTogether` 用的是 Shift+[ 的『』，按法沒變，不用改。

可以照抄的 Windows 版測試，在 `windows/tests/WindowsTests.cpp` 的 `WindowsPunctuationTests` 四項：

- 半形符號直接送出
- ⌃＋標點進組字區
- 候選順序
- 組字中打半形符號

Windows 版的實作可以參考：

- `windows/engine/Punctuation.cpp`：`Style::Windows` 的表、`groups`、`alternatives`。
- `windows/engine/InputSession.cpp`：`handleCharacter` 的 ctrl 分支、`characterWouldBeHandled`。

---

## 2. 拼注音時的 Backspace：刪最靠近游標的注音（Mac 版 2026-11-26 完成）

### 規格

拼字區有注音時按 Backspace，刪掉**顯示在最後面**（最靠近游標）的那個符號，順序是韻母 → 介音 → 聲母，不再是「最後輸入的那個」。

使用者回報的例子：

1. 先打 ㄏㄨ，在打聲調之前再打 ㄈ。ㄈ 會取代 ㄏ，拼字區變成 ㄈㄨ。
2. 這時按 Backspace：要刪掉 ㄨ，剩下 ㄈ。現在 Mac 版刪的是 ㄈ（最後輸入的），剩下 ㄨ。

### 要改的地方

- `Sources/BangbangEngine/Bopomofo.swift` 的 `BopomofoComposer`：
  - 拿掉記錄輸入順序的 `order`。
  - `backspace()` 改成：有韻母就清韻母，否則有介音就清介音，否則清聲母。
- 參考實作：`windows/engine/Bopomofo.cpp` 的 `BopomofoComposer::backspace`。

### 測試

- `testComposerReplacesSlotAndBackspaces`：ㄅ、ㄚ、ㄇ（取代 ㄅ）之後是「ㄇㄚ」。按 Backspace 後預期改成「ㄇ」（原本是「ㄚ」），再按一次就變成空的。
- 可以照抄 `windows/tests/WindowsTests.cpp` 的 `BackspaceTests.DeletesComponentNearestTheCursor`：打 `cjz`（ㄏ ㄨ ㄈ），Backspace 後是「ㄈ」。

---

## 第 1、2 項改完之後

- 更新 `docs/DESIGN_AND_PORTING.md`：
  - 3.2 節：Backspace 改成「刪掉最靠近游標的那個符號」。
  - 3.5 節：換成新的標點表，並補上 ⌃＋標點。
- 跑 `swift test`，並請使用者實際打字確認：上面兩張表的每個按鍵，以及 ㄏㄨ＋ㄈ 的 Backspace。
- 告訴使用者 Windows 版可以跟著整理，下次在 Windows 上處理：
  - Windows 引擎為了讓移植的測試照 Mac 舊規格跑，保留了 `Punctuation::Style::Mac`。
  - `windows/tests/EngineTests.cpp` 裡的移植測試也還是舊預期。
  - Mac 版改完後，這些都可以拿掉或改成新規格，讓兩邊的測試再對齊。

---

## 第 1、2 項的完成紀錄（Mac 版，2026-11-26）

第 1、2 項都已在 Mac 版 0.3.1 完成。和上面規格不同的地方：

- **全形標點的修飾鍵用 ⌥（Option），不是 ⌃**：使用者指定，避開終端機裡 ⌃[ 等於 Esc，以及 App 常用的 ⌃ 快捷鍵。
  - 引擎的按鍵事件是 `KeyEvent.option(Character)`，對應表是 `Punctuation.option`。其餘的表、候選分組、`alternatives` 的找法都照本文件。
  - 外殼只在「只按著 ⌥（沒有 Shift、⌘、⌃）＋這六個鍵」時交給引擎，其他 ⌥ 組合鍵（例如 ⌥← 跳一個字）照舊交還給 App。
  - 代價：棒棒注音啟用時，⌥＋這六個鍵原本的特殊符號（≤ ≥ … æ “ ‘）打不出來。
- **Caps Lock 鎖定大寫時按 ⌥＋標點**：使用者選了「直接送出全形標點」（`insertText`，不進組字區、沒有候選）。

驗證：

- 單元測試：改了 4 個照舊按法寫的測試；照抄 Windows 版新增 5 個（`WindowsPunctuationTests` 4 項、`BackspaceTests` 1 項）。共 42 個，全部通過；三組正確率不變（99.4%／82.8%／82.1%）。
- 用 `bangbang-tool keys` 搭配真模型，逐一確認上面兩張表的每個按鍵、候選順序，以及 ㄏㄨ＋ㄈ 的 Backspace。`keys` 新增 `<opt:,>`（⌥＋鍵）、`<shift:,>`（Shift＋鍵）的寫法。
- 設計文件 3.2、3.5、3.6、3.8 節與第 6 節的決策紀錄、README 都已更新。

**Windows 版之後可以整理**（下次在 Windows 上處理）：

- Mac 版的標點現在和 Windows 配置相同，只差修飾鍵（Mac ⌥、Windows Ctrl）。`Punctuation::Style::Mac` 可以拿掉，引擎預設改用新規格。
- `windows/tests/EngineTests.cpp` 裡從 Mac 移植的測試還是舊預期，可以照 Mac 版這次的修改對齊。Mac 版改的 4 個測試：`testComposerReplacesSlotAndBackspaces`、`testFullWidthPunctuationEntersComposition`、`testSymbolCandidates`、`testSymbolCandidatesInsideSentence`。

---

## 背景（第 3、4 項）

2026-12-02 使用者覺得選字「笨笨的」，舉了四個例子。用 `bangbang-tool` 查過，原因各不相同（Mac 版用同一套引擎與模型，問題一樣）：

| 例子 | 原因 | 處理 |
|---|---|---|
| 打 ㄨㄟˋ ㄕㄚˊ 得到「未啥」 | 小麥詞庫只收了「為啥 ㄨㄟˊ ㄕㄚˊ」，打 ㄨㄟˋ 找不到這個詞，逐字湊出「未啥」（語料有「未→啥」的雙連詞，「為啥」則被當成一個詞統計） | 第 4 項：補充讀音表 |
| 「我今年10」接著打 ㄙㄨㄟˋ 得到「遂」 | 數字後面被當成句首：log P(遂\|`<s>`) = −10.05 比「歲」的 −11.64 高；但不看句首時「歲」−7.58 遠高於「遂」−10.97。建模型時已經規定「數字後面不算句首」，打字時卻沒有照做 | 第 3 項：引擎 |
| 單打 ㄓㄣ 得到「針」 | 使用者 11/24 手動選過一次「針」（記憶檔裡有 `<s>\t針\tㄓㄣ`），模型本身是「真」 | 設計如此；再選一次「真」就回來 |
| 單打 ㄘˊ 得到「茲」 | 「茲」有 ㄗ、ㄘˊ 兩個讀音，ㄘˊ 只用在「龜茲」；但它不在讀音比例表與破音字順位表，`baseReadingWeight` 給兩個讀音都是 1，等於把 ㄗ 的用法全算到 ㄘˊ 上 | 第 4 項：自動估計讀音比例 |

後兩類不只這幾個字：有 2,911 個破音字既不在 `data/reading-weights.txt`、也不在 `heterophony*.list`。例如單打 ㄈㄤˇ 選成「放」，候選清單裡 ㄒㄧㄢˇ 的第二名是「洗」、ㄙㄜˋ 的前三名有「圾」、ㄒㄧㄢˋ 的前三名有「見」。

---

## 3. 引擎：數字、英文後面不算句首

### 規格

組字區裡直接輸入的字元（標點、英文、數字、空白）之後，下一個詞的上下文改成和建模型時切段相同（`CorpusCounter.processDocument`）：

- 數字、英文字母（半形或全形，範圍同 `CorpusCounter.isAlphanumeric`）之後：**不知道前文**。下一個詞只用 log P(w)（不乘退回權重、不查雙連詞），不加隔詞搭配。
- 半形空白（U+0020）：沿用它前面的情況。例如「10 歲」的空白後面還是「不知道前文」，「中文 字」的空白後面是句子邊界。
- 其他（標點、全形空白、`%` 之類的符號）之後：句子邊界 `<s>`，和現在一樣。

選字記憶也要跟著：數字、英文後面的選字記在「不知道前文」那一格，檔案裡的前一個詞寫成 `<none>`。這樣在數字後面選一次就會記住（只記讀音那一格的話，每次只加 0.8 分，常常蓋不過）。舊版讀到 `<none>` 會因為找不到這個詞而略過，不會出錯。

Mac 版用 Caps Lock 切英文時會先送出組字區，數字通常不在組字區裡，所以這項在 Mac 上主要影響數字鍵盤與 Shift＋字母。但為了兩邊選字一致、記憶檔格式相容，還是照改。

### 要改的地方（參考 Windows 版，括號裡是對應的 C++）

- `Sources/BangbangEngine/LanguageModel.swift`（`windows/engine/LanguageModel.h`）
  - 新增 `static let noContext: UInt32 = 0xFFFF_FFFF` 與 `static let noContextText = "<none>"`。它不是詞表裡的詞，不能拿去查 `words`。
  - `logProb(prev, word)`：`prev == noContext` 時回傳 `logUnigram[word]`。
  - `skip(prev2, word)`：`prev2` 是 `boundary` 或 `noContext` 時回傳 0。
- `Sources/BangbangEngine/Decoder.swift`（`windows/engine/Decoder.cpp`）
  - 新增 `contextAfterLiteral(_ text: String, before: UInt32) -> UInt32` 與 `contextAt(_ walk: [WalkNode], _ position: Int) -> UInt32`：
    - `contextAt` 從頭依序走過選字結果：遇到詞就換成那個詞，遇到直接輸入的字元就換成 `contextAfterLiteral(字元, 目前的上下文)`。
    - 剛好結束在 `position` 時回傳；`position` 是 0、或落在某個詞中間時，回傳句子邊界。
  - `decode`：直接輸入的字元節點，狀態裡的 `prevWord` 改存「它後面的詞要用的上下文」。
    - 起點是 0 的字元節點：`prevWord = contextAfterLiteral(字元, context)`。
    - 其他字元節點：取最好的那一條之後，`prevWord = contextAfterLiteral(字元, 那一條的 prevWord)`。
    - 前一格是字元節點時，`prevWord = states[m][0].prevWord`（原本是 `LanguageModel.boundary`）；`prev2` 照舊是 `boundary`。
  - `candidates`：前一個詞改用 `contextAt(walk, span.start)`。
- `Sources/BangbangEngine/Composition.swift` 的 `wordEnding(at:)`：改成 `contextAt(walk, position)`。學習時傳給 `UserModel.learn` 的就是它。
- `Sources/BangbangEngine/UserModel.swift`（`windows/engine/UserModel.cpp`）
  - 學習：前一個詞是 `noContext` 時，檔案裡的鍵寫成 `"<none>\t詞\t讀音"`。
  - 載入：上下文鍵的第一段是 `<none>` 時，對應到 `noContext`。
  - 上下文加分算「這格語言模型首選的分數」時用 `logProb(noContext, …)`，也就是單詞機率。

### 測試

- 照抄 `windows/tests/WindowsTests.cpp` 的 `DecoderContextTests` 兩項：`contextAfterLiteral` 的規則表、`contextAt` 走選字結果。
- 真模型測試，照抄 `windows/tests/RealModelTests.cpp`：
  - `DigitsAreNotSentenceStart`：打「我今年」（`ji3rup su06`）、字元 `1` `0`、ㄙㄨㄟˋ（`njo4`），得到「我今年10歲」，候選第一名是「歲」；數字後面加半形空白也一樣。
  - `MemoryAfterDigits`：在數字後面改選「碎」，記憶檔裡有 `<none>\t碎\tㄙㄨㄟˋ`，重新載入後數字後面就是「碎」。
- 三組評測（`bangbang-tool eval`）的測試句都沒有英數，結果必須**完全不變**。Windows 版改完後：日常 99.4%，保留句全部 20000 句 81.7%（逐字 97.07%），新聞全部 25010 句 82.5%（逐字 97.42%），和改之前一樣。

---

## 4. 建模型：補讀音、自動估計破音字的讀音比例

這一項改的是 `bangbang-tool build-lm`（`Sources/bangbang-tool/`），改完要重建 `build/bangbang-v3.lm`。

### 4.1 補充讀音表

- `data/extra-mappings.txt` 已經建好（Windows 這邊加的），格式同 `BPMFMappings.txt`：`詞 讀音1 讀音2 ...`，`#` 開頭是註解。目前只有一行：`為啥 ㄨㄟˋ ㄕㄚˊ`。
- `SourceDictionary.init` 加一個參數讀它：每一行照 `BPMFMappings.txt` 的方式 `add(word, syllables)`，並加進 `phrases`，讓 `typedVariant` 也套用。只增加讀音，不取代原本的讀音。
- `build-lm` 加選項 `--extra <檔案>`，`scripts/build-model.sh` 加上 `--extra data/extra-mappings.txt`。
- 之後發現讀音錯的詞都加在這個檔案。

### 4.2 破音字讀音比例：沒有資料的字自動估計

現在的 `ModelBuilder.baseReadingWeight`：有讀音比例表（`curatedWeights`）就用；在破音字順位表（`heterophony`）就給 1／0.5／0.25；**都沒有就所有讀音都給 1**。改成最後這種情況用小麥詞庫的詞頻估計：

- **證據**：在 `SourceDictionary` 裡，對 `BPMFMappings.txt` 與 `extra-mappings.txt` 的每一個多字詞（原本的讀音，不含 `typedVariant` 補的），取它的小麥詞頻 `occ`（`phrase.occ`，扣除 `exclusion.txt` 之後）。詞裡第 i 個字以第 i 個讀音出現，就 `evidence[字][讀音] += occ + 1`。
- **權重**（只用在「不在 curated、也不在 heterophony、而且有兩個以上讀音」的字）：
  - `top` = 非輕聲（˙）讀音裡最大的 `evidence`；全部都是輕聲才用全部讀音的最大值。
  - `top < 3`（證據太少）：維持現在的做法，所有讀音都給 1。
  - 否則 `weight(讀音) = max((evidence + 1) / (top + 1), rare)`，輕聲讀音最多是 1。也就是最常見的讀音是 1，其他依比例降，最低到現有的 `rare` 下限。
  - 輕聲不拿來壓低其他讀音，是為了避免像「東西 ㄒㄧ˙」這種常見的輕聲詞，把「西 ㄒㄧ」單打的權重拉下來。
- **報告**：建模型時另外輸出一份清單，列出因為這條規則而有讀音權重 < 0.5 的字。內容是字、各讀音的證據與權重，依字頻排序，方便使用者抽查。

### 4.3 建好之後檢查

- `swift test` 全部通過。
- 用 `bangbang-tool` 確認：
  - `convert ㄨㄟˋ ㄕㄚˊ` → 為啥
  - `convert ㄘˊ` → 詞（`lookup ㄘˊ` 第一名是「詞」）
  - `convert ㄈㄤˇ` 不是「放」
  - `lookup ㄒㄧㄢˇ` 前三名沒有「洗」，`lookup ㄙㄜˋ` 前三名沒有「圾」，`lookup ㄒㄧㄢˋ` 前三名沒有「見」
- 三組評測和改之前比較，把前後數字寫進 `docs/DESIGN_AND_PORTING.md` 5.2 節。任何一組整句正確率下降超過 0.2%，先看 4.2 的報告找原因，再決定。
- 更新 `docs/DESIGN_AND_PORTING.md` 4.1、4.2 節（補充讀音表、自動估計的規則）。
- 新的 `build/bangbang-v3.lm` 請使用者複製到 Windows 電腦的同一個位置（repo 的 `build/`）。Windows 那邊再重做安裝檔。
  - Windows 的 `RealModelTests.ModelHeaderMatchesMacBuild` 會檢查詞數 161860 與雙連詞數 9781286。只加讀音不會改變這兩個數字；如果變了，請告訴使用者，Windows 的測試要跟著改。
