import AppKit

/// Окно настроек: папка записей, Whisper URL, длина чанка, язык, подсказки ассистента,
/// интервал, отправка записей в ассистента. Пишет в UserDefaults (без хардкод-секретов).
/// Применяется со следующей записи (config перечитывается на «Старт»).
final class SettingsWindowController {
    private var window: NSWindow?
    private var pathField: NSTextField?
    private var whisperField: NSTextField?
    private var chunkField: NSTextField?
    private var langField: NSTextField?
    private var intervalField: NSTextField?
    private var providerPopup: NSPopUpButton?
    private var assistantCheck: NSButton?
    private var sendCheck: NSButton?
    private var profileView: NSTextView?

    func show() {
        if window == nil { build() }
        loadValues()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 590),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "\(L.appName) — Настройки"
        w.isReleasedWhenClosed = false
        let v = w.contentView!

        func label(_ text: String, _ y: CGFloat) {
            let l = NSTextField(labelWithString: text)
            l.frame = NSRect(x: 16, y: y, width: 150, height: 20)
            l.alignment = .right
            v.addSubview(l)
        }

        label("Папка записей:", 538)
        let pf = NSTextField(frame: NSRect(x: 176, y: 536, width: 190, height: 24))
        pf.isEditable = false
        pf.lineBreakMode = .byTruncatingMiddle
        v.addSubview(pf); pathField = pf
        let choose = NSButton(frame: NSRect(x: 372, y: 534, width: 82, height: 28))
        choose.title = "Выбрать…"; choose.bezelStyle = .rounded
        choose.target = self; choose.action = #selector(chooseFolder)
        v.addSubview(choose)

        label("AI движок:", 498)
        let provider = NSPopUpButton(frame: NSRect(x: 176, y: 494, width: 278, height: 30))
        provider.addItems(withTitles: [LLMProviderMode.auto.title, LLMProviderMode.claude.title, LLMProviderMode.codex.title])
        v.addSubview(provider); providerPopup = provider

        label("Whisper URL:", 458)
        let wf = NSTextField(frame: NSRect(x: 176, y: 456, width: 278, height: 24))
        v.addSubview(wf); whisperField = wf

        label("Длина чанка (сек):", 418)
        let cf = NSTextField(frame: NSRect(x: 176, y: 416, width: 80, height: 24))
        v.addSubview(cf); chunkField = cf

        label("Язык (ru/en):", 378)
        let lf = NSTextField(frame: NSRect(x: 176, y: 376, width: 80, height: 24))
        v.addSubview(lf); langField = lf

        label("Интервал подсказок (сек):", 338)
        let intf = NSTextField(frame: NSRect(x: 176, y: 336, width: 80, height: 24))
        v.addSubview(intf); intervalField = intf

        let chk = NSButton(checkboxWithTitle: "Подсказки ассистента (Opus/Sonnet) + сводка на «Стоп»",
                           target: self, action: nil)
        chk.frame = NSRect(x: 176, y: 300, width: 290, height: 22)
        v.addSubview(chk); assistantCheck = chk

        let sc = NSButton(checkboxWithTitle: "Отправлять записи в ассистента (Telegram)",
                          target: self, action: nil)
        sc.frame = NSRect(x: 176, y: 272, width: 290, height: 22)
        sc.isHidden = AppConfig.load().publicMode   // маршрут в Telegram есть только у владельца
        v.addSubview(sc); sendCheck = sc

        // Поле «О себе» (0.6.1): чем человек занимается и в чём помогать на созвонах — идёт в подсказки и сводку.
        let pl = NSTextField(labelWithString: "О себе: чем вы занимаетесь и в чём помогать на созвонах")
        pl.frame = NSRect(x: 16, y: 240, width: 438, height: 18)
        pl.font = .systemFont(ofSize: 13, weight: .medium)
        v.addSubview(pl)
        let ph = NSTextField(wrappingLabelWithString: "Например: «Продаю настройку рекламы малому бизнесу. Помогай отвечать на “дорого”». По этому тексту копилот подбирает реплики и сводку.")
        ph.frame = NSRect(x: 16, y: 206, width: 438, height: 32)
        ph.font = .systemFont(ofSize: 11)
        ph.textColor = .secondaryLabelColor
        v.addSubview(ph)
        let scroll = NSScrollView(frame: NSRect(x: 16, y: 64, width: 438, height: 136))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 136))
        tv.isRichText = false
        tv.font = .systemFont(ofSize: 13)
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainerInset = NSSize(width: 4, height: 6)
        scroll.documentView = tv
        v.addSubview(scroll); profileView = tv

        let save = NSButton(frame: NSRect(x: 350, y: 18, width: 104, height: 32))
        save.title = "Сохранить"; save.bezelStyle = .rounded; save.keyEquivalent = "\r"
        save.target = self; save.action = #selector(saveSettings)
        v.addSubview(save)

        let cancel = NSButton(frame: NSRect(x: 252, y: 18, width: 90, height: 32))
        cancel.title = "Отмена"; cancel.bezelStyle = .rounded
        cancel.target = self; cancel.action = #selector(closeWin)
        v.addSubview(cancel)

        self.window = w
    }

    private func loadValues() {
        let c = AppConfig.load()
        pathField?.stringValue = c.recordingsDir.path
        whisperField?.stringValue = c.whisperURL.absoluteString
        chunkField?.stringValue = String(Int(c.chunkSeconds))
        langField?.stringValue = c.language
        intervalField?.stringValue = String(Int(c.suggestionIntervalSec))
        let providerIndex: Int
        switch c.llmProviderMode {
        case .auto: providerIndex = 0
        case .claude: providerIndex = 1
        case .codex: providerIndex = 2
        }
        providerPopup?.selectItem(at: providerIndex)
        assistantCheck?.state = c.assistantEnabled ? .on : .off
        sendCheck?.state = c.sendToAssistant ? .on : .off
        profileView?.string = UserDefaults.standard.string(forKey: "ownerProfile") ?? ""
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Выбрать"
        if panel.runModal() == .OK, let url = panel.url {
            pathField?.stringValue = url.path
        }
    }

    @objc private func saveSettings() {
        let d = UserDefaults.standard
        if let p = pathField?.stringValue, !p.isEmpty { d.set(p, forKey: "recordingsDir") }
        if let u = whisperField?.stringValue, !u.isEmpty { d.set(u, forKey: "whisperURL") }
        if let cs = chunkField?.stringValue, let n = Double(cs), n > 0 { d.set(n, forKey: "chunkSeconds") }
        if let lg = langField?.stringValue, !lg.isEmpty { d.set(lg, forKey: "language") }
        if let iv = intervalField?.stringValue, let n = Double(iv), n > 0 { d.set(n, forKey: "suggestionIntervalSec") }
        let provider: LLMProviderMode
        switch providerPopup?.indexOfSelectedItem ?? 0 {
        case 1: provider = .claude
        case 2: provider = .codex
        default: provider = .auto
        }
        d.set(provider.rawValue, forKey: "llmProviderMode")
        d.set(assistantCheck?.state == .on, forKey: "assistantEnabled")
        d.set(sendCheck?.state == .on, forKey: "sendToAssistant")
        d.set((profileView?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines), forKey: "ownerProfile")
        closeWin()
    }

    @objc private func closeWin() { window?.close() }
}
