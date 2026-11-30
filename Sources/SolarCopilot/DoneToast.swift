import AppKit

/// Плашка «Claude закончил» в правом верхнем углу: текст последнего ответа, звук, клик открывает
/// приложение, где шла сессия. Заменяет внешний terminal-notifier. Вызывается ссылкой
/// solarcopilot://done?title=…&body=…&app=<bundle id> (в личной сборке copilotmac://) из Stop-хука Claude Code (30.11.2026).
/// Выключатель: defaults com.solar.copilot claudeDoneEnabled. Звук: claudeDoneSoundMode = off | system | folder
/// (folder = случайный файл из папки со своими звуками, claudeDoneSoundDir или Application Support/SolarCopilot/sounds).
@MainActor
final class DoneToast: NSObject {
    static let shared = DoneToast()

    enum SoundMode: String { case off, system, folder }

    /// Меню поменяло настройку — владелец меню перерисовывает его.
    var onChange: (() -> Void)?
    private var player: NSSound?

    static var soundMode: SoundMode {
        let d = UserDefaults.standard
        if let raw = d.string(forKey: "claudeDoneSoundMode"), let m = SoundMode(rawValue: raw) { return m }
        return (d.object(forKey: "claudeDoneSound") as? Bool ?? true) ? .system : .off   // прежний выключатель
    }

    /// Папка со своими звуками: случайный файл на каждое уведомление.
    static var soundsDir: URL {
        if let p = UserDefaults.standard.string(forKey: "claudeDoneSoundDir"), !p.isEmpty { return URL(fileURLWithPath: p) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SolarCopilot/sounds", isDirectory: true)
    }

    /// События Claude Code (0.7.0). У каждого своя подпапка звуков: sounds/done, sounds/ask, sounds/start, sounds/prompt.
    enum Kind: String {
        case done      // Claude дописал ответ — плашка + звук
        case ask       // Claude ждёт разрешения или выбора — плашка + звук
        case start     // началась сессия — только звук, если в подпапке есть файлы
        case prompt    // отправлен запрос — только звук, если в подпапке есть файлы

        var hasToast: Bool { self == .done || self == .ask }
        var header: String { self == .ask ? "Claude ждёт вас" : "Claude закончил" }
    }

    private static func soundFiles(_ sub: String? = nil) -> [URL] {
        let exts: Set<String> = ["mp3", "wav", "aiff", "aif", "m4a", "caf"]
        let dir = sub.map { soundsDir.appendingPathComponent($0, isDirectory: true) } ?? soundsDir
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return items.filter { exts.contains($0.pathExtension.lowercased()) }
    }

    private static func allSoundFilesCount() -> Int {
        soundFiles().count + ["done", "ask", "start", "prompt"].reduce(0) { $0 + soundFiles($1).count }
    }

    private func playSound(_ kind: Kind = .done) {
        switch Self.soundMode {
        case .off: return
        case .system: if kind.hasToast { NSSound(named: "Glass")?.play() }
        case .folder:
            var files = Self.soundFiles(kind.rawValue)
            if files.isEmpty, kind == .done { files = Self.soundFiles() }      // звуки без подпапок = звуки на «закончил»
            if let f = files.randomElement(), let snd = NSSound(contentsOf: f, byReference: true) {
                player?.stop(); player = snd; snd.play()
            } else if kind.hasToast {
                NSSound(named: "Glass")?.play()   // под это событие своих звуков нет — обычный
            }
        }
    }

    /// Пункт меню: показывать ли плашку, когда Claude ждёт разрешения или выбора.
    func askMenuItem() -> NSMenuItem {
        let on = UserDefaults.standard.object(forKey: "claudeAskEnabled") as? Bool ?? true
        let item = NSMenuItem(title: on ? "      ⮑ Когда Claude ждёт вас ✓" : "      ⮑ Когда Claude ждёт вас — выкл",
                              action: #selector(toggleAsk), keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func toggleAsk() {
        let d = UserDefaults.standard
        d.set(!(d.object(forKey: "claudeAskEnabled") as? Bool ?? true), forKey: "claudeAskEnabled")
        onChange?()
    }

    /// Единая точка входа для ссылок …://event?kind=…&title=…&body=…&app=…&link=…&session=… (и старой …://done?…).
    func handle(host: String?, query q: [String: String]) {
        let kind: Kind = host == "done" ? .done : (Kind(rawValue: q["kind"] ?? "done") ?? .done)
        let d = UserDefaults.standard
        guard d.object(forKey: "claudeDoneEnabled") as? Bool ?? true else { return }
        if kind == .ask, !(d.object(forKey: "claudeAskEnabled") as? Bool ?? true) { return }
        if kind.hasToast {
            show(kind: kind, title: q["title"] ?? "", body: q["body"] ?? "", app: q["app"], link: q["link"], session: q["session"])
        } else {
            playSound(kind)
        }
    }

    // MARK: - Подключение к Claude Code (общее для меню и окна настроек)

    /// Все ли события уже прописаны в настройках Claude Code.
    static var hookInstalled: Bool {
        let f = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
        guard let s = try? String(contentsOf: f, encoding: .utf8) else { return false }
        return s.contains("notify-done.sh ask") && s.contains("notify-done.sh prompt")
    }

    /// Запускает установщик из ресурсов приложения и показывает итог. true = подключено.
    @discardableResult
    func connectToClaudeCode() -> Bool {
        let alert = NSAlert()
        NSApp.activate(ignoringOtherApps: true)
        guard let script = Bundle.main.resourceURL?.appendingPathComponent("claude-done/install.sh"),
              FileManager.default.fileExists(atPath: script.path) else {
            alert.messageText = "Не нашёл установщик внутри приложения"
            alert.informativeText = "Переустановите приложение из свежего архива."
            alert.runModal(); return false
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script.path]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run(); p.waitUntilExit() } catch {
            alert.messageText = "Не получилось подключить"; alert.informativeText = error.localizedDescription
            alert.runModal(); return false
        }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ok = p.terminationStatus == 0
        alert.messageText = ok ? "Уведомления Claude Code подключены" : "Не получилось подключить"
        alert.informativeText = ok
            ? "Откройте новую сессию Claude Code: после каждого ответа в правом верхнем углу появится плашка. Клик по ней открывает нужную сессию."
            : (out.isEmpty ? "Установщик завершился с ошибкой." : out)
        alert.runModal()
        onChange?()
        return ok
    }

    // MARK: - Пункт меню «Звук»

    func soundMenuItem() -> NSMenuItem {
        let mode = Self.soundMode
        let title: String
        switch mode {
        case .off: title = "      ⮑ Звук — выкл"
        case .system: title = "      ⮑ Звук: стандартный ✓"
        case .folder: title = "      ⮑ Звук: свои (\(Self.allSoundFilesCount())) ✓"
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        func add(_ t: String, _ sel: Selector, on: Bool = false) {
            let i = NSMenuItem(title: t, action: sel, keyEquivalent: "")
            i.target = self; i.state = on ? .on : .off
            sub.addItem(i)
        }
        add("Без звука", #selector(setSoundOff), on: mode == .off)
        add("Стандартный звук Mac", #selector(setSoundSystem), on: mode == .system)
        add("Свои звуки из папки (по событиям)", #selector(setSoundFolder), on: mode == .folder)
        sub.addItem(.separator())
        add("Выбрать папку со звуками…", #selector(chooseSoundsDir))
        add("Открыть папку со звуками", #selector(openSoundsDir))
        item.submenu = sub
        return item
    }

    private func setMode(_ m: SoundMode) {
        UserDefaults.standard.set(m.rawValue, forKey: "claudeDoneSoundMode")
        onChange?()
    }

    @objc private func setSoundOff() { setMode(.off) }
    @objc private func setSoundSystem() { setMode(.system); playSound() }
    @objc private func setSoundFolder() {
        try? FileManager.default.createDirectory(at: Self.soundsDir, withIntermediateDirectories: true)
        setMode(.folder)
        for sub in ["done", "ask", "start", "prompt"] {
            try? FileManager.default.createDirectory(at: Self.soundsDir.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        if Self.allSoundFilesCount() == 0 { NSWorkspace.shared.open(Self.soundsDir) } else { playSound() }
    }

    @objc private func chooseSoundsDir() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        panel.prompt = "Выбрать"
        panel.message = "Папка со звуками. Подпапки done, ask, start, prompt — под разные события; файлы без подпапки играют, когда Claude закончил"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            UserDefaults.standard.set(url.path, forKey: "claudeDoneSoundDir")
            setMode(.folder)
            playSound()
        }
    }

    @objc private func openSoundsDir() {
        try? FileManager.default.createDirectory(at: Self.soundsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Self.soundsDir)
    }

    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private var activateBundle: String?
    private var sessionLink: URL?

    private final class ClickView: NSView {
        var onClick: (() -> Void)?
        override func mouseDown(with event: NSEvent) { onClick?() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    func show(kind: Kind = .done, title: String, body: String, app: String?, link: String? = nil, session: String? = nil) {
        let d = UserDefaults.standard
        guard d.object(forKey: "claudeDoneEnabled") as? Bool ?? true else { return }
        activateBundle = app
        // Ссылка на сессию: открываем только ссылки приложения Claude, ничего другого.
        sessionLink = link.flatMap { URL(string: $0) }.flatMap { $0.scheme == "claude" ? $0 : nil }
        let sessionName = (session ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        hideWork?.cancel()
        panel?.orderOut(nil)

        let w: CGFloat = 384, h: CGFloat = 104, pad: CGFloat = 16
        let root = ClickView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(calibratedWhite: 0.99, alpha: 1).cgColor
        root.layer?.cornerRadius = 16
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor(calibratedWhite: 0.0, alpha: 0.08).cgColor
        root.onClick = { [weak self] in self?.clicked() }

        let dot = NSView(frame: NSRect(x: pad, y: h - pad - 9, width: 8, height: 8))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.layer?.backgroundColor = (kind == .ask
            ? NSColor(calibratedRed: 0.96, green: 0.55, blue: 0.10, alpha: 1)
            : NSColor(calibratedRed: 0.16, green: 0.72, blue: 0.40, alpha: 1)).cgColor
        root.addSubview(dot)

        func label(_ s: String, _ font: NSFont, _ color: NSColor, lines: Int, frame: NSRect) {
            let f = NSTextField(labelWithString: s)
            f.font = font; f.textColor = color
            f.maximumNumberOfLines = lines
            f.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
            f.cell?.truncatesLastVisibleLine = true
            f.frame = frame
            root.addSubview(f)
        }
        let ink = NSColor(calibratedWhite: 0.10, alpha: 1)
        label(sessionName.isEmpty ? kind.header : "\(kind.header) · \(sessionName)", .systemFont(ofSize: 11, weight: .medium), NSColor(calibratedWhite: 0.42, alpha: 1),
              lines: 1, frame: NSRect(x: pad + 14, y: h - pad - 13, width: w - pad * 2 - 14, height: 15))
        label(title.isEmpty ? (kind == .ask ? "Нужен ваш ответ" : "Готово") : title, .systemFont(ofSize: 14, weight: .semibold), ink,
              lines: 1, frame: NSRect(x: pad, y: h - pad - 38, width: w - pad * 2, height: 19))
        label(body, .systemFont(ofSize: 12.5), NSColor(calibratedWhite: 0.28, alpha: 1),
              lines: 2, frame: NSRect(x: pad, y: pad - 4, width: w - pad * 2, height: 36))

        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(x: screen.maxX - w - 16, y: screen.maxY - h - 12)
        let p = NSPanel(contentRect: NSRect(origin: origin, size: NSSize(width: w, height: h)),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.contentView = root
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.18; p.animator().alphaValue = 1 }, completionHandler: { p.alphaValue = 1 })
        panel = p

        playSound(kind)

        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    private func hide() {
        guard let p = panel else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; p.animator().alphaValue = 0 },
                                             completionHandler: { p.orderOut(nil) })
        panel = nil
    }

    private func clicked() {
        hideWork?.cancel()
        if let link = sessionLink {
            NSWorkspace.shared.open(link)          // сразу нужная сессия в приложении Claude
        } else if let b = activateBundle, !b.isEmpty,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: b).first {
            app.activate(options: [.activateAllWindows])
        }
        hide()
    }
}
