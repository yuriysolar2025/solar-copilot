import AppKit

/// Окно настроек: папка записей, Whisper URL, длина чанка, язык, подсказки ассистента,
/// интервал, отправка записей в ассистента. Пишет в UserDefaults (без хардкод-секретов).
/// Применяется со следующей записи (config перечитывается на «Старт»).
@MainActor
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
    private var doneCheck: NSButton?
    private var askCheck: NSButton?
    private var soundPopup: NSPopUpButton?
    private var connectStatus: NSTextField?

    func show() {
        if window == nil { build() }
        loadValues()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 750),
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

        label("Папка записей:", 698)
        let pf = NSTextField(frame: NSRect(x: 176, y: 696, width: 190, height: 24))
        pf.isEditable = false
        pf.lineBreakMode = .byTruncatingMiddle
        v.addSubview(pf); pathField = pf
        let choose = NSButton(frame: NSRect(x: 372, y: 694, width: 82, height: 28))
        choose.title = "Выбрать…"; choose.bezelStyle = .rounded
        choose.target = self; choose.action = #selector(chooseFolder)
        v.addSubview(choose)

        label("AI движок:", 658)
        let provider = NSPopUpButton(frame: NSRect(x: 176, y: 654, width: 278, height: 30))
        provider.addItems(withTitles: [LLMProviderMode.auto.title, LLMProviderMode.claude.title, LLMProviderMode.codex.title])
        v.addSubview(provider); providerPopup = provider

        label("Whisper URL:", 618)
        let wf = NSTextField(frame: NSRect(x: 176, y: 616, width: 278, height: 24))
        v.addSubview(wf); whisperField = wf

        label("Длина чанка (сек):", 578)
        let cf = NSTextField(frame: NSRect(x: 176, y: 576, width: 80, height: 24))
        v.addSubview(cf); chunkField = cf

        label("Язык (ru/en):", 538)
        let lf = NSTextField(frame: NSRect(x: 176, y: 536, width: 80, height: 24))
        v.addSubview(lf); langField = lf

        label("Интервал подсказок (сек):", 498)
        let intf = NSTextField(frame: NSRect(x: 176, y: 496, width: 80, height: 24))
        v.addSubview(intf); intervalField = intf

        let chk = NSButton(checkboxWithTitle: "Подсказки ассистента (Opus/Sonnet) + сводка на «Стоп»",
                           target: self, action: nil)
        chk.frame = NSRect(x: 176, y: 460, width: 290, height: 22)
        v.addSubview(chk); assistantCheck = chk

        let sc = NSButton(checkboxWithTitle: "Отправлять записи в ассистента (Telegram)",
                          target: self, action: nil)
        sc.frame = NSRect(x: 176, y: 432, width: 290, height: 22)
        sc.isHidden = AppConfig.load().publicMode   // маршрут в Telegram есть только у владельца
        v.addSubview(sc); sendCheck = sc

        // Поле «О себе» (0.6.1): чем человек занимается и в чём помогать на созвонах — идёт в подсказки и сводку.
        let pl = NSTextField(labelWithString: "О себе: чем вы занимаетесь и в чём помогать на созвонах")
        pl.frame = NSRect(x: 16, y: 400, width: 438, height: 18)
        pl.font = .systemFont(ofSize: 13, weight: .medium)
        v.addSubview(pl)
        let ph = NSTextField(wrappingLabelWithString: "Например: «Продаю настройку рекламы малому бизнесу. Помогай отвечать на “дорого”». По этому тексту копилот подбирает реплики и сводку.")
        ph.frame = NSRect(x: 16, y: 366, width: 438, height: 32)
        ph.font = .systemFont(ofSize: 11)
        ph.textColor = .secondaryLabelColor
        v.addSubview(ph)
        let scroll = NSScrollView(frame: NSRect(x: 16, y: 224, width: 438, height: 136))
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

        // Уведомления Claude Code (0.7.0): те же настройки, что в меню, для тех, у кого значка в строке меню нет.
        let nl = NSTextField(labelWithString: "Уведомления Claude Code")
        nl.frame = NSRect(x: 16, y: 192, width: 438, height: 18)
        nl.font = .systemFont(ofSize: 13, weight: .medium)
        v.addSubview(nl)
        let dn = NSButton(checkboxWithTitle: "Плашка, когда Claude закончил ответ", target: nil, action: nil)
        dn.frame = NSRect(x: 16, y: 166, width: 438, height: 20)
        v.addSubview(dn); doneCheck = dn
        let ak = NSButton(checkboxWithTitle: "Плашка, когда Claude ждёт разрешения или выбора", target: nil, action: nil)
        ak.frame = NSRect(x: 16, y: 142, width: 438, height: 20)
        v.addSubview(ak); askCheck = ak
        let sl = NSTextField(labelWithString: "Звук:")
        sl.frame = NSRect(x: 16, y: 112, width: 44, height: 20)
        v.addSubview(sl)
        let sp = NSPopUpButton(frame: NSRect(x: 62, y: 108, width: 230, height: 28))
        sp.addItems(withTitles: ["Без звука", "Стандартный звук Mac", "Свои звуки из папки"])
        v.addSubview(sp); soundPopup = sp
        let sf = NSButton(frame: NSRect(x: 298, y: 106, width: 156, height: 30))
        sf.title = "Папка звуков"; sf.bezelStyle = .rounded
        sf.target = self; sf.action = #selector(openSoundsFolder)
        v.addSubview(sf)
        let cb = NSButton(frame: NSRect(x: 12, y: 66, width: 250, height: 30))
        cb.title = "Подключить к Claude Code…"; cb.bezelStyle = .rounded
        cb.target = self; cb.action = #selector(connectClaude)
        v.addSubview(cb)
        let cs = NSTextField(labelWithString: "")
        cs.frame = NSRect(x: 268, y: 72, width: 186, height: 18)
        cs.font = .systemFont(ofSize: 11); cs.textColor = .secondaryLabelColor
        v.addSubview(cs); connectStatus = cs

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
        let ud = UserDefaults.standard
        doneCheck?.state = (ud.object(forKey: "claudeDoneEnabled") as? Bool ?? true) ? .on : .off
        askCheck?.state = (ud.object(forKey: "claudeAskEnabled") as? Bool ?? true) ? .on : .off
        switch DoneToast.soundMode { case .off: soundPopup?.selectItem(at: 0); case .system: soundPopup?.selectItem(at: 1); case .folder: soundPopup?.selectItem(at: 2) }
        connectStatus?.stringValue = DoneToast.hookInstalled ? "подключено ✓" : "не подключено"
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
        d.set(doneCheck?.state == .on, forKey: "claudeDoneEnabled")
        d.set(askCheck?.state == .on, forKey: "claudeAskEnabled")
        d.set(["off", "system", "folder"][max(0, min(2, soundPopup?.indexOfSelectedItem ?? 1))], forKey: "claudeDoneSoundMode")
        closeWin()
    }

    @objc private func openSoundsFolder() {
        for sub in ["done", "ask", "start", "prompt"] {
            try? FileManager.default.createDirectory(at: DoneToast.soundsDir.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        NSWorkspace.shared.open(DoneToast.soundsDir)
    }

    @objc private func connectClaude() {
        DoneToast.shared.connectToClaudeCode()
        connectStatus?.stringValue = DoneToast.hookInstalled ? "подключено ✓" : "не подключено"
    }

    @objc private func closeWin() { window?.close() }
}
