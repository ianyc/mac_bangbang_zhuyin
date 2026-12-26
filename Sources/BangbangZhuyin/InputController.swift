import AppKit
import BangbangEngine
import BangbangNeural
import InputMethodKit

/// 全部輸入視窗共用的語言模型與選字記憶。
enum Shared {
    static let lm: LanguageModel? = {
        guard let url = Bundle.main.url(forResource: "bangbang", withExtension: "lm") else {
            NSLog("BangbangZhuyin: 找不到 bangbang.lm")
            return nil
        }
        do {
            return try LanguageModel.load(from: url)
        } catch {
            NSLog("BangbangZhuyin: 無法載入語言模型：\(error)")
            return nil
        }
    }()

    private static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!

    /// 神經網路模型（設計文件 5.5）。只供自用，不在安裝檔裡，由 scripts/install.sh 複製過去；沒有的話只用語言模型。
    static let model = LiveModel(url: support.appendingPathComponent("BangbangZhuyin/bangbang.nn"))

    static let userModel: UserModel? = lm.map { lm in
        let fm = FileManager.default
        let file = support.appendingPathComponent("BangbangZhuyin/user-model.json")
        // 0.1 版英文名稱是 BunbunZhuyin：第一次啟動時把舊的選字記憶複製過來。
        let legacy = support.appendingPathComponent("BunbunZhuyin/user-model.json")
        if !fm.fileExists(atPath: file.path), fm.fileExists(atPath: legacy.path) {
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.copyItem(at: legacy, to: file)
        }
        return UserModel(lm: lm, fileURL: file)
    }

    static let candidatePanel = CandidatePanel()
}

/// 每個 App 的輸入區各有一個 controller，負責把按鍵交給 InputSession，再把結果顯示到 App 裡。
@objc(BangbangInputController)
final class BangbangInputController: IMKInputController {
    private var session: InputSession?
    /// 這個 App 讀文件內容太慢的次數。慢了三次就不再問它游標前面的文字。
    private var slowReads = 0

    override init!(server: IMKServer!, delegate: Any!, client inputClient: Any!) {
        super.init(server: server, delegate: delegate, client: inputClient)
        if let lm = Shared.lm { session = InputSession(lm: lm, userModel: Shared.userModel) }
    }

    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.rawValue)
    }

    override func activateServer(_ sender: Any!) {
        session?.reset()
        Shared.candidatePanel.hide()
    }

    override func deactivateServer(_ sender: Any!) {
        commitAll(sender)
        Shared.candidatePanel.hide()
    }

    override func commitComposition(_ sender: Any!) {
        commitAll(sender)
    }

    override func menu() -> NSMenu! {
        let menu = NSMenu()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let title = NSMenuItem(title: "棒棒注音 \(version)", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        let status: String?
        switch Shared.model.status {
        case .missing: status = nil
        case .loading: status = "神經網路模型：載入中"
        case .ready: status = "神經網路模型：使用中"
        case .failed: status = "神經網路模型：無法載入"
        }
        if let status {
            let item = NSMenuItem(title: status, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        return menu
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event, event.type == .keyDown, let session,
              let client = sender as? (IMKTextInput & NSObjectProtocol) else { return false }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Command / Control 組合鍵交給 App。
        if !flags.intersection([.command, .control]).isEmpty { return passToApp() }
        let mapped = KeyMapping.keyEvent(from: event)
        // Option 只接「⌥＋標點」打全形標點；其他 Option 組合鍵（例如 ⌥← 跳一個字）交給 App。
        var fullWidth: String?
        if flags.contains(.option) {
            guard case .option(let c)? = mapped, let p = Punctuation.option[c] else { return passToApp() }
            fullWidth = p
        }
        // Caps Lock 鎖定大寫時直接輸出英文；⌥＋標點直接送出全形標點（不進組字區、沒有候選）。
        if flags.contains(.capsLock) {
            if session.isComposing { commitAll(client) }
            guard let fullWidth else { return passToApp() }
            client.insertText(fullWidth, replacementRange: NSRange(location: NSNotFound, length: 0))
            return true
        }
        guard let key = mapped else {
            return session.isComposing
        }

        let wasComposing = session.isComposing
        let output = session.handle(key)
        if !output.commit.isEmpty {
            client.insertText(output.commit, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        if output.beep { NSSound.beep() }
        if !wasComposing, session.isComposing {
            Shared.model.wake()
            readPrecedingText(client)
        }
        askModel(client)
        updateClient(client)
        return output.handled
    }

    /// 不經過 session、直接交給 App 的按鍵（⌘V、⌥←、英文）可能改了內容或游標，不知道前面是什麼字了。
    private func passToApp() -> Bool {
        if let session, !session.isComposing { session.precedingText = "" }
        return false
    }

    /// 開始組字時，讀文件裡游標前面的幾個字給神經網路模型當前文（只在記憶體裡用，不會存下來）。
    /// App 不支援、或說游標在最前面（有些 App 不支援時也這樣回答）時，用 session 自己記得的、剛送出的字。
    private func readPrecedingText(_ client: IMKTextInput & NSObjectProtocol) {
        guard let session, Shared.model.status == .ready, slowReads < 3 else { return }
        let start = ProcessInfo.processInfo.systemUptime
        let location = client.selectedRange().location
        if location != NSNotFound, location > 0 {
            let length = min(location, 2 * ModelInput.contextLimit)
            let range = NSRange(location: location - length, length: length)
            if let text = client.attributedSubstring(from: range)?.string, !text.isEmpty { session.precedingText = text }
        }
        if ProcessInfo.processInfo.systemUptime - start > 0.02 { slowReads += 1 }
    }

    /// 組字區有變時，讓神經網路模型重新選字。來得及就馬上套用；來不及就先顯示目前的結果，算完再更新。
    private func askModel(_ client: IMKTextInput & NSObjectProtocol) {
        guard let session, session.candidateList == nil, let input = session.modelInput else { return }
        let output = Shared.model.solve(input) { [weak self] output in
            guard let self, self.session?.apply(output, for: input) == true else { return }
            self.updateClient(client)
        }
        if let output { session.apply(output, for: input) }
    }

    private func commitAll(_ sender: Any?) {
        guard let session, session.isComposing else { return }
        let text = session.commitAll()
        if let client = (sender as? (IMKTextInput & NSObjectProtocol)) ?? client() {
            if !text.isEmpty { client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        }
        Shared.candidatePanel.hide()
    }

    /// 更新 App 裡帶底線的組字文字與候選字視窗。
    private func updateClient(_ client: IMKTextInput & NSObjectProtocol) {
        guard let session else { return }
        let text = session.markedText
        let attributed = NSMutableAttributedString(string: text, attributes: [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .markedClauseSegment: 0,
        ])
        var candidateUTF16Start = 0
        if let range = session.candidateRange {
            let prefix = String(text.prefix(range.lowerBound))
            let span = String(text.dropFirst(range.lowerBound).prefix(range.count))
            candidateUTF16Start = prefix.utf16.count
            let nsRange = NSRange(location: candidateUTF16Start, length: span.utf16.count)
            attributed.addAttributes([.underlineStyle: NSUnderlineStyle.thick.rawValue, .markedClauseSegment: 1], range: nsRange)
        }
        let cursor = String(text.prefix(session.markedCursor)).utf16.count
        client.setMarkedText(attributed, selectionRange: NSRange(location: cursor, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))

        if let list = session.candidateList {
            var lineRect = NSRect.zero
            client.attributes(forCharacterIndex: candidateUTF16Start, lineHeightRectangle: &lineRect)
            if lineRect == .zero {
                let mouse = NSEvent.mouseLocation
                lineRect = NSRect(x: mouse.x, y: mouse.y, width: 1, height: 18)
            }
            Shared.candidatePanel.show(list, below: lineRect)
        } else {
            Shared.candidatePanel.hide()
        }
    }
}
