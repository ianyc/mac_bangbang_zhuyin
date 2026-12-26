# Windows 版待辦：跟上 Mac 版 0.3.4

> 這份是給 Windows 版的 Claude Code 讀的工作說明（2026-12-04 由 Mac 版建立）。
> `docs/MAC_TODO.md` 的四項 Mac 版都已完成，那份檔案已經刪除（可從 git 歷史查看）。Windows 還沒做的事整理在這裡。
> 每一項改完之後，請在該項標題後面寫上完成日期；全部完成就刪掉這份檔案。

## 1. 換上新的模型檔

使用者會把 Mac 上重建的 `build/bangbang-v3.lm` 複製到 Windows 的 repo 的 `build/`。換好之後重做安裝檔。

這次重建改了什麼（設計文件 4.1、4.2）：

- 補充讀音表 `data/extra-mappings.txt`：打 ㄨㄟˋ ㄕㄚˊ 是「為啥」。
- 沒有資料的破音字自動估計讀音比例：單打 ㄈㄤˇ 不再是「放」，ㄒㄧㄢˇ、ㄒㄧㄢˋ 的候選前三名不再有「洗」「見」。
- 「圾」列入 `data/discouraged-chars.txt`：ㄙㄜˋ 的候選前三名不再有「圾」。
- 「那」唸 ㄋㄚˇ 扣約 10 分（2026-12-26 再重建一次，在這之前複製的檔案要再換）：ㄋㄚˇ ㄅㄧㄢ、ㄋㄚˇ ㄕˊ、ㄋㄚˇ ㄅㄣˇ ㄕㄨ 是「哪邊」「哪時」「哪本書」，不再是「那…」。打 ㄋㄚˋ 照舊是「那」。引擎不用改。

和舊模型比較：

- 詞數 161860、雙連詞數 9781286、最長詞長 9 都沒變，`RealModelTests.ModelHeaderMatchesMacBuild` 不用改。檔頭只有讀音數、音節數、候選數多一點（新增的「為啥 ㄨㄟˋ ㄕㄚˊ」）。
- `RealModelTests` 其他寫死的選字結果都已在 Mac 上用新模型確認過：越更新越難用、中文輸入法、中聞、我今年10歲／碎、我愛你／妳。
- 三組評測沒有下降：日常 99.4%，保留句 20000 句 81.7%（錯的句數 3,658 → 3,657），新聞 25010 句 82.5%（4,372 → 4,365）。
- 12-26 那次只動「那」的讀音權重（候選順序跟著變），檔頭完全相同；保留句錯的句數 3,657 → 3,655，日常和新聞不變。

建議把 Mac 版的 `RealModelTests.testReadings` 和 `testThirdToneNaIsWhich` 移植過來，以後重建模型時自動檢查：

- `convert ㄨㄟˋ ㄕㄚˊ`、`convert ㄨㄟˊ ㄕㄚˊ` 都是「為啥」；`ㄌㄜˋ ㄙㄜˋ` 是「垃圾」。
- `lookup ㄘˊ` 第一名是「詞」；`convert ㄘˊ` 是「詞」（要先做第 2 項）。
- `convert ㄈㄤˇ` 不是「放」；`lookup ㄈㄤˋ` 第一名是「放」。
- `lookup ㄒㄧㄢˇ` 前三名沒有「洗」，`lookup ㄒㄧˇ` 前三名有「洗」。
- `lookup ㄒㄧㄢˋ` 前三名沒有「見」，`lookup ㄐㄧㄢˋ` 前三名有「見」。
- `lookup ㄙㄜˋ` 前三名沒有「圾」。
- `convert ㄋㄚˇ ㄅㄧㄢ`、`ㄋㄚˇ ㄕˊ`、`ㄋㄚˇ ㄓ` 是「哪邊」「哪時」「哪隻」，`convert ㄋㄚˋ ㄅㄧㄢ` 是「那邊」；`lookup ㄋㄚˇ ㄆㄚˋ` 要有「那怕」（詞庫只列了這個讀音）。

## 2. 引擎：組字區只有一個音節時只看字頻

### 規格

- 組字區只有一個音節、沒有其他字時，這個音節的上下文是「不知道前文」（`kNoContext`，只看單詞機率），不是句子邊界。打第二個字（音節或直接輸入的字元）之後，第一個字照舊以句首計算。
- 原因：單打一個字常是插入或改字，不一定在句首。用句首的統計，ㄘˊ 會是「雌」（維基常以「雌魚」「雌鳥」開頭，這些詞不在詞庫裡）、ㄍㄜˋ 是「各」、ㄕㄨ 是「舒」、ㄞˋ 是「艾」、ㄙㄨㄟˋ 是「遂」、ㄏㄠˋ 是「好」。1,413 個音節裡有 212 個不同。使用者 2026-12-04 同意改成看字頻。
- 選字記憶跟著改：單打時的選字記在 `<none>` 那一格，和數字、英文後面共用。以前單打選過、記在 `<s>` 的字，只在句首（打兩個字以上）時套用；單打時要再選一次才會記住。

### 要改的地方（括號是 Mac 版對應的程式）

- 新增 `leadingContext(tokens)`：`tokens` 只有一個、而且是音節時回傳 `kNoContext`，否則回傳句子邊界（`Decoder.swift` 的 `leadingContext`）。
- `decode`：傳進來的 context 是句子邊界時，改用 `leadingContext(tokens)`。
- `contextAt(walk, position, start)`：加參數 `start`（預設句子邊界）。`position` 是 0 時回傳 `start`；從頭走選字結果時，上下文也從 `start` 開始。
- `candidates`：前一個詞改用 `contextAt(walk, span.start, leadingContext(tokens))`。
- `Composition::wordEnding`：改用 `contextAt(walk_, position, leadingContext(tokens_))`。學習時傳給 `UserModel::learn` 的就是它。

### 測試（Mac 版的對應項目在 `Tests/BangbangEngineTests/BangbangEngineTests.swift`）

- 新增 `DecoderContextTests.testLoneSyllableUsesWordFrequency`（迷你模型，`<s>`→越 −0.5）：
  - `leadingContext` 的規則：一個音節是 `kNoContext`；兩個音節、只有一個標點、空的都是句子邊界。
  - 單打 ㄩㄝˋ 是「月」，候選依序「月」「越」；ㄩㄝˋ ㄍㄥ 是「越更」；「，」＋ㄩㄝˋ 是「，越」。
  - 單打時選「越」之後：下次單打是「越」；「好」＋數字鍵盤 1＋ㄩㄝˋ 是「好1越」（同一格）。
- `testDigitsAndLettersAreNotSentenceStart` 裡「句首」那一項，改成打兩個音節（ㄩㄝˋ ㄍㄥ → 越更）。
- 記憶測試裡要測「句首」那一格的，改成先打「，」再打 ㄋㄧˇ（Mac 版的 `pick`／`defaultChoice` 多了 `atSentenceStart` 參數）：
  - `testMemoryAfterDigits`：重新載入後，單打 ㄋㄧˇ 是「妳」（和數字後面同一格）；句首是「你」；在句首選「你」之後，檔案裡有 `<none>\t妳\tㄋㄧˇ` 和 `<s>\t你\tㄋㄧˇ`。
  - `testLoadsOldFormat`：舊格式的 `<s>\t妳` 在句首生效。
  - `testReloadsWhenFileIsReplaced`：另一台電腦的記憶檔改成 `<none>\t妳\tㄋㄧˇ`（單打選過「妳」）。
  - Windows 自己的記憶測試（多個程式共用、合併、MSIX 轉存）如果也用單打 ㄋㄧˇ 測 `<s>`，同樣要改。
- 真模型 `RealModelTests.testLoneSyllableUsesWordFrequency`：單打 `h6`、`ek4`、`gj `、`94`、`njo4`、`cl4` 分別是「詞」「個」「書」「愛」「歲」「號」，候選第一名也一樣；`ek4jo4` 是「各位」。
- 三組評測的測試句至少 4 個字，結果必須逐句不變。

## 3. 第 1、2 項（標點、Backspace）留下的整理

- Mac 版的標點和 Windows 配置相同，只差修飾鍵（Mac ⌥、Windows Ctrl）。`Punctuation::Style::Mac` 可以拿掉，引擎預設改用新規格。
- `windows/tests/EngineTests.cpp` 裡從 Mac 移植的測試還是舊預期，可以照 Mac 版對齊。Mac 版改過的 4 個測試：`testComposerReplacesSlotAndBackspaces`、`testFullWidthPunctuationEntersComposition`、`testSymbolCandidates`、`testSymbolCandidatesInsideSentence`。
