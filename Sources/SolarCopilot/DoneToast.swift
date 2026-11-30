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

    private static func soundFiles() -> [URL] {
        let exts: Set<String> = ["mp3", "wav", "aiff", "aif", "m4a", "caf"]
        let items = (try? FileManager.default.contentsOfDirectory(at: soundsDir, includingPropertiesForKeys: nil)) ?? []
        return items.filter { exts.contains($0.pathExtension.lowercased()) }
    }

    private func playSound() {
        switch Self.soundMode {
        case .off: return
        case .system: NSSound(named: "Glass")?.play()
        case .folder:
            if let f = Self.soundFiles().randomElement(), let snd = NSSound(contentsOf: f, byReference: true) {
                player?.stop(); player = snd; snd.play()
            } else {
                NSSound(named: "Glass")?.play()   // папка пустая — обычный звук
            }
        }
    }

    // MARK: - Пункт меню «Звук»

    func soundMenuItem() -> NSMenuItem {
        let mode = Self.soundMode
        let title: String
        switch mode {
        case .off: title = "      ⮑ Звук — выкл"
        case .system: title = "      ⮑ Звук: стандартный ✓"
        case .folder: title = "      ⮑ Звук: свои (\(Self.soundFiles().count)) ✓"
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
        add("Свои звуки из папки (случайный)", #selector(setSoundFolder), on: mode == .folder)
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
        if Self.soundFiles().isEmpty { NSWorkspace.shared.open(Self.soundsDir) } else { playSound() }
    }

    @objc private func chooseSoundsDir() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        panel.prompt = "Выбрать"
        panel.message = "Папка с mp3, wav, aiff или m4a: на каждое уведомление играет случайный файл"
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

    private final class ClickView: NSView {
        var onClick: (() -> Void)?
        override func mouseDown(with event: NSEvent) { onClick?() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    func show(title: String, body: String, app: String?) {
        let d = UserDefaults.standard
        guard d.object(forKey: "claudeDoneEnabled") as? Bool ?? true else { return }
        activateBundle = app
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
        dot.layer?.backgroundColor = NSColor(calibratedRed: 0.16, green: 0.72, blue: 0.40, alpha: 1).cgColor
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
        label("Claude закончил", .systemFont(ofSize: 11, weight: .medium), NSColor(calibratedWhite: 0.42, alpha: 1),
              lines: 1, frame: NSRect(x: pad + 14, y: h - pad - 13, width: w - pad * 2 - 14, height: 15))
        label(title.isEmpty ? "Готово" : title, .systemFont(ofSize: 14, weight: .semibold), ink,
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

        playSound()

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
        if let b = activateBundle, !b.isEmpty,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: b).first {
            app.activate(options: [.activateAllWindows])
        }
        hide()
    }
}
