import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Хоткей переключателя раскладки: **чистый тап левого Option** (keycode 58).
/// «Чистый» = нажал-отпустил без других клавиш между и быстрее порога — иначе это
/// Option+буква (спецсимвол €/диакритика), не триггер. По триггеру зовёт
/// `LayoutSwitcher.fixSelectionOrLastWord()`.
///
/// Свой listen-only CGEventTap (не трогаем отлаженный `DictationController`).
/// TCC те же, что у диктовки: Input Monitoring (tap) уже выдан. Маска включает
/// keyDown — чтобы знать, была ли между press/release Option другая клавиша.
@MainActor
final class LayoutSwitchController {
    private let cfg: AppConfig
    private let switcher = LayoutSwitcher()
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private var optionDownAt: CFTimeInterval = 0
    private var optionHeld = false
    private var otherKeyWhileOption = false

    /// Верхний порог «тапа»: дольше — считаем намеренным удержанием, не триггер.
    private let tapThreshold = 0.7

    // ── Автомат (Phase 2): накопление текущего слова для авто-детекта раскладки ──
    private var wordBuffer = ""
    private var autoBusy = false   // глушит собственные синтетические backspace/type
    // ── Быстрый ручной путь (30.11.2026): что напечатано с последнего пробела/клика ──
    private var typedToken = ""
    private var typedStale = false  // стёрли больше, чем помним → экрану не верим до пробела/клика
    private var appObserver: NSObjectProtocol?
    /// Приложения, где автомат вреден (терминалы/IDE — там команды, пароли, код).
    private static let appBlacklist = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "io.alacritty", "org.alacritty",
        "com.microsoft.VSCode", "com.apple.dt.Xcode", "com.sublimetext",
        "com.jetbrains", "org.gnu.Emacs", "com.github.atom", "md.obsidian",
        "com.googlecode.iterm2", "co.zeit.hyper",
    ]

    var onStatus: ((String) -> Void)? {
        didSet { switcher.onStatus = onStatus }
    }

    init(cfg: AppConfig) { self.cfg = cfg }

    var isActive: Bool { tap != nil }

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        // flagsChanged (модификаторы) + keyDown (засечь другую клавишу при зажатом Option).
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
                 | CGEventMask(1 << CGEventType.keyDown.rawValue)
                 | CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
                 | CGEventMask(1 << CGEventType.rightMouseDown.rawValue)
                 | CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            if let refcon = refcon {
                let me = Unmanaged<LayoutSwitchController>.fromOpaque(refcon).takeUnretainedValue()
                me.handle(type: type, event: event)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                        options: .listenOnly, eventsOfInterest: mask,
                                        callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            LayoutSwitcher.logf("start: tapCreate=NIL — нет Input Monitoring (или deny-кэш, нужен перезапуск).")
            return false
        }
        tap = t
        LayoutSwitcher.logf("start: tap СОЗДАН ✅ (левый Option, keycode \(cfg.layoutSwitchKeycode))")
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        runLoopSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        // Сменилось приложение → напечатанное слово осталось в другом окне, память сбрасываем.
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.typedToken = ""; self?.typedStale = false; self?.wordBuffer = "" }
        }
        return true
    }

    func stop() {
        if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let o = appObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); appObserver = nil }
        runLoopSource = nil
        tap = nil
        optionHeld = false
    }

    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return
        }
        // Во время конвертации игнорируем собственные синтетические события.
        if switcher.isBusy { return }

        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            // клик = курсор переехал: начинаем слово с чистого листа
            typedToken = ""; typedStale = false; wordBuffer = ""
            return
        }

        let keycode = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .keyDown {
            if optionHeld { otherKeyWhileOption = true }   // Option+что-то = не триггер
            if !autoBusy {
                trackTyped(event)
                if cfg.layoutAutoEnabled { feedAuto(event) }
            }
            return
        }

        // flagsChanged — только наш хоткей-keycode (левый Option по умолчанию)
        guard keycode == Int64(cfg.layoutSwitchKeycode) else { return }
        let optionNow = event.flags.contains(.maskAlternate)

        if optionNow && !optionHeld {
            optionHeld = true
            otherKeyWhileOption = false
            optionDownAt = CACurrentMediaTime()
        } else if !optionNow && optionHeld {
            optionHeld = false
            let dur = CACurrentMediaTime() - optionDownAt
            if !otherKeyWhileOption && dur < tapThreshold {
                LayoutSwitcher.logf("trigger: чистый тап левого Option (\(String(format: "%.2f", dur))с)")
                // Порядок: 1) поле читается напрямую — мгновенно и точно; 2) помним напечатанное — мгновенно;
                // 3) старый путь через выделение и буфер обмена.
                if switcher.fixViaAccessibility() {
                    typedToken = ""; typedStale = true; wordBuffer = ""
                } else if !fastFixTyped() {
                    typedToken = ""; typedStale = true; wordBuffer = ""
                    switcher.fixSelectionOrLastWord()
                }
            }
        }
    }

    // MARK: - Быстрый ручной путь: помним напечатанное слово

    /// Ведёт `typedToken` — символы, напечатанные подряд с последнего пробела, клика или перехода.
    private func trackTyped(_ event: CGEvent) {
        let keycode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        if flags.contains(.maskCommand) || flags.contains(.maskControl) { typedToken = ""; typedStale = false; return }
        if Self.resetKeys.contains(keycode) { typedToken = ""; typedStale = false; return }
        if keycode == 51 {                                   // backspace
            if typedToken.isEmpty { typedStale = true } else { typedToken.removeLast() }
            return
        }
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &chars)
        guard length > 0 else { return }
        for ch in String(utf16CodeUnits: chars, count: length) {
            if ch == " " || ch.isNewline || ch == "\t" {
                typedToken = ""; typedStale = false          // новое слово начнётся с чистого листа
            } else if ch.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value) }) {
                typedToken.append(ch)
                if typedToken.count > 60 { typedToken = ""; typedStale = true }
            }
        }
    }

    /// Заменить только что напечатанное слово без буфера обмена: стереть и впечатать в другой раскладке.
    private func fastFixTyped() -> Bool {
        guard !typedStale, !typedToken.isEmpty, !IsSecureEventInputEnabled() else { return false }
        let (converted, toRussian) = LayoutSwitcher.convert(typedToken)
        guard converted != typedToken else { return false }
        autoBusy = true
        LayoutSwitcher.logf("fix(быстро): \"\(typedToken)\" → \"\(converted)\" (→\(toRussian ? "RU" : "EN"))")
        sendBackspaces(typedToken.count)
        LayoutSwitcher.selectLayout(russian: toRussian)
        typeText(converted)
        typedToken = converted
        wordBuffer = converted
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in self?.autoBusy = false }
        return true
    }

    // MARK: - Автомат раскладки (Phase 2)

    /// Накапливает текущее слово из keyDown; на разделителе анализирует и при
    /// необходимости автозаменяет раскладку. listen-only: слово уже на экране,
    /// замена идёт постфактум (как Punto) — стереть и впечатать правильное.
    private func feedAuto(_ event: CGEvent) {
        let keycode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        // Cmd/Ctrl-комбо = хоткей/навигация → курсор/контекст сменился, сброс слова.
        if flags.contains(.maskCommand) || flags.contains(.maskControl) { wordBuffer = ""; return }
        // Навигация / Enter / Tab / Esc → слово завершено перемещением, БЕЗ замены.
        if Self.resetKeys.contains(keycode) { wordBuffer = ""; return }
        if keycode == 51 { if !wordBuffer.isEmpty { wordBuffer.removeLast() }; return }  // backspace

        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &chars)
        guard length > 0, let ch = String(utf16CodeUnits: chars, count: length).first else { return }

        if ch.isLetter {
            wordBuffer.append(ch)
            if wordBuffer.count > 40 { wordBuffer = "" }   // слишком длинно — не слово
        } else if AutoLayoutEngine.layoutPunct.contains(ch), wordBuffer.count < 40,
                  !wordBuffer.unicodeScalars.contains(where: { $0.value >= 0x0400 && $0.value <= 0x04FF }) {
            // На латинской раскладке знак может быть русской буквой (. = ю, , = б, ; = ж…):
            // слово не рвём, решаем на пробеле целиком (30.11.2026).
            wordBuffer.append(ch)
        } else {
            let word = wordBuffer
            wordBuffer = ""
            if word.count >= 3 { maybeAutoReplace(word, separator: String(ch)) }
        }
    }

    /// Стрелки, Home/End/PageUp/Down, Return, Tab, Esc — сбрасывают слово без замены.
    private static let resetKeys: Set<Int64> = [123, 124, 125, 126, 115, 116, 117, 119, 36, 48, 53, 76]

    private func maybeAutoReplace(_ word: String, separator: String) {
        if IsSecureEventInputEnabled() { return }        // поле пароля
        if isBlacklistedApp() { return }                 // терминал/IDE
        if let (converted, toRussian) = AutoLayoutEngine.analyzeToken(word) {
            autoBusy = true
            LayoutSwitcher.logf("auto: \"\(word)\" → \"\(converted)\" (\(toRussian ? "RU" : "EN"))")
            sendBackspaces(word.count + separator.count)     // стереть слово + разделитель
            LayoutSwitcher.selectLayout(russian: toRussian)  // переключить системную раскладку
            typeText(converted + separator)                  // впечатать правильное + разделитель
            // на экране теперь исправленное слово: быстрый ручной путь должен знать об этом
            if separator == " " { typedToken = ""; typedStale = false } else { typedToken = converted + separator }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in self?.autoBusy = false }
            return
        }

        // Автоисправление опечаток (перестановка букв) отключено 04.11.2026 по решению
        // Юрия: правило ломало слова вне словаря («пунто»→«путно»).
        // `AutoLayoutEngine.correctedRussianTypo` оставлен для возможного возврата.
    }

    private func isBlacklistedApp() -> Bool {
        guard let bid = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return Self.appBlacklist.contains { bid == $0 || bid.hasPrefix($0) }
    }

    private func sendBackspaces(_ n: Int) {
        let src = CGEventSource(stateID: .combinedSessionState)
        for _ in 0..<max(0, n) {
            CGEvent(keyboardEventSource: src, virtualKey: 51, keyDown: true)?.post(tap: .cghidEventTap)
            CGEvent(keyboardEventSource: src, virtualKey: 51, keyDown: false)?.post(tap: .cghidEventTap)
        }
    }

    /// Впечатать строку напрямую через unicode-payload (не трогая буфер обмена).
    private func typeText(_ text: String) {
        let src = CGEventSource(stateID: .combinedSessionState)
        var u = Array(text.utf16)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true) {
            down.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
            up.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
            up.post(tap: .cghidEventTap)
        }
    }
}
