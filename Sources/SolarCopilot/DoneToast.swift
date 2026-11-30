import AppKit

/// Плашка «Claude закончил» в правом верхнем углу: текст последнего ответа, звук, клик открывает
/// приложение, где шла сессия. Заменяет внешний terminal-notifier. Вызывается ссылкой
/// solarcopilot://done?title=…&body=…&app=<bundle id> (в личной сборке copilotmac://) из Stop-хука Claude Code (30.11.2026).
/// Выключатели: defaults write com.solar.copilot claudeDoneEnabled -bool false; claudeDoneSound -bool false.
@MainActor
final class DoneToast {
    static let shared = DoneToast()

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

        if d.object(forKey: "claudeDoneSound") as? Bool ?? true { NSSound(named: "Glass")?.play() }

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
