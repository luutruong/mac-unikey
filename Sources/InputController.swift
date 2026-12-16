import Cocoa
import InputMethodKit
import os

private let log = Logger(subsystem: "com.luutruong.inputmethod.MacUnikey", category: "return")

// Every word is composed as marked text (thin underline) and committed at word end.
// In-place rewriting via insertText(replacementRange:) proved unreliable: Chromium/Electron
// apply edits asynchronously and editors like Sublime Text mis-track the range -> dropped or
// duplicated characters. Marked text is the path every text view supports.

// A Return that arrives while a word is marked is treated as part of the composition by many
// chat boxes (Chromium/Electron flag it keyCode 229; native Telegram too) -> newline, not send.
// So Return commits the word, is swallowed and re-posted once the word is plain text.
// Chromium is detected by its resource pack (cached per bundle id) for the no-permission fallback.
private var chromiumCache: [String: Bool] = [:]
private func isChromium(_ bundleID: String?) -> Bool {
    guard let id = bundleID else { return false }
    if let v = chromiumCache[id] { return v }
    var v = false
    if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
        let fw = app.appendingPathComponent("Contents/Frameworks")
        let items = (try? FileManager.default.contentsOfDirectory(atPath: fw.path)) ?? []
        v = items.contains { FileManager.default.fileExists(atPath: fw.appendingPathComponent("\($0)/Resources/chrome_100_percent.pak").path) }
    }
    chromiumCache[id] = v
    return v
}

// Re-posting keys needs the Accessibility permission; ask macOS once per launch.
// Returns false when it can't post (no permission / app not found).
private var askedPostAccess = false
private func repost(_ event: NSEvent, to bundleID: String) -> Bool {
    guard CGPreflightPostEventAccess() else {
        if !askedPostAccess { askedPostAccess = true; _ = CGRequestPostEventAccess() }
        return false
    }
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
    guard let pid = (apps.first { $0.isActive } ?? apps.first)?.processIdentifier else { return false }
    let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue))
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { // let the app apply the commit first
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: event.keyCode, keyDown: down)
            e?.flags = flags
            e?.postToPid(pid)
        }
    }
    return true
}

// Auto-capitalize only in chat apps: elsewhere (code, search boxes, terminals) a capital is unwanted.
private let capitalizeApps: Set<String> = [
    "ru.keepcoder.Telegram", "com.tdesktop.Telegram", // Telegram, Telegram Desktop
    "net.whatsapp.WhatsApp", "desktop.WhatsApp", // WhatsApp, old Electron WhatsApp
]

private var loggedFontApps = Set<String>() // log the marked-text font once per app (debugging)
private var loggedModeApps = Set<String>()
// Apps whose selectedRange doesn't follow typing (Sublime Text): direct mode would drop every
// word after its first letter, so they get marked text. Learned from resets, kept until restart.
private var cursorMisses: [String: Int] = [:]
private var markedApps = Set<String>()

// Typing log, to improve the English/Vietnamese rules from real use: one tab-separated line per
// finished word (keys typed -> text committed) and per Delete (what was on screen), with the app.
// Built in only with `./build.sh --enable-logging`; written to ~/Library/Application Support/MacUnikey/.
// Password fields never reach input methods.
#if TYPING_LOG
private let typingLogURL: URL = {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MacUnikey")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("typing.log")
}()
private let typingLogFile: FileHandle? = {
    if !FileManager.default.fileExists(atPath: typingLogURL.path) {
        FileManager.default.createFile(atPath: typingLogURL.path, contents: nil)
    }
    let h = try? FileHandle(forWritingTo: typingLogURL)
    _ = try? h?.seekToEnd()
    return h
}()
private let logDate = ISO8601DateFormatter()
private func logTyping(_ fields: String...) {
    let line = ([logDate.string(from: Date())] + fields).joined(separator: "\t") + "\n"
    typingLogFile?.write(Data(line.utf8))
}
#else
private func logTyping(_ fields: String...) {}
#endif

@objc(InputController)
class InputController: IMKInputController {
    private var word = Word() // the word being typed; all typing decisions live in Word.swift
    private var markedStyle: [NSAttributedString.Key: Any]? // per word, see markedAttributes
    // Direct mode (native apps like Telegram, TextEdit): the word is typed straight into the text
    // and rewritten in place, with no marked text — marked text gets redrawn in another font there
    // (Telegram reports no font), so the line shakes. `start`/`shown` = where the word sits.
    // Chromium/Electron apps apply edits asynchronously, so they keep marked text (start = NSNotFound).
    private var start = NSNotFound
    private var shown = 0
    private var shownText = "" // what direct mode last put in the document
    private var markedReplace: NSRange? // marked mode, resumed word: the letters the first marked text replaces
    private let noRange = NSRange(location: NSNotFound, length: 0)
    private var afterDelete = false // last key was a Delete the app handled: the next word may continue the text
    private var sentence = SentenceStart()

    private var autoCapitalize: Bool {
        get { UserDefaults.standard.object(forKey: "autoCapitalize") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoCapitalize") }
    }

    private var macrosOn: Bool {
        get { UserDefaults.standard.object(forKey: "macrosOn") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "macrosOn") }
    }

    private var method: Method {
        get { Method(rawValue: UserDefaults.standard.string(forKey: "method") ?? "") ?? .telex }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "method") }
    }

    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.rawValue)
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let client = sender as? IMKTextInput else { return false }
        guard event.type == .keyDown else { return false }
        let resume = afterDelete
        afterDelete = false
        // Direct mode: the cursor isn't where we left the word. If the word is still right before it,
        // only our offset was stale: keep typing it. Otherwise (click, other edit) forget the word.
        if !word.isEmpty, start != NSNotFound, !wordAtCursor(client) {
            let at = client.selectedRange().location
            let id = client.bundleIdentifier() ?? "?"
            logTyping("reset", id, word.raw, shownText, "at \(at) start \(start)")
            // Sublime Text: right after a word's first letter the cursor is still where the word began
            // (the app didn't report the letter we let through). A click elsewhere after a one-letter word
            // (Telegram: switching chats) is not a miss; counting it put Telegram in marked mode -> shaking.
            if word.raw.count == 1 && at == start { cursorMisses[id, default: 0] += 1 } else { cursorMisses[id] = 0 }
            if cursorMisses[id, default: 0] >= 2, markedApps.insert(id).inserted { logTyping("marked", id) }
            reset()
            sentence.clear()
        }
        if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            sentence.clear(); commit(client); return false
        }
        if event.keyCode == 36 || event.keyCode == 76, word.isEmpty { // Return with no word: passes through
            log.notice("Return passthrough in \(client.bundleIdentifier() ?? "?", privacy: .public)")
        }
        // Return on marked text, or in direct mode when committing rewrites the word (gõ tắt "ko" -> "không"):
        // Telegram applies that edit after sending, leaving "hông" in the emptied input. Re-post Return after the edit.
        if (event.keyCode == 36 || event.keyCode == 76), !word.isEmpty, let id = client.bundleIdentifier() {
            sentence.clear() // not after Return, see SentenceStart
            let marked = start == NSNotFound
            let changed = commit(client)
            guard marked || changed else { return false }
            let posted = repost(event, to: id)
            log.notice("Return in \(id, privacy: .public): marked=\(marked, privacy: .public) reposted=\(posted, privacy: .public) access=\(CGPreflightPostEventAccess(), privacy: .public)")
            if posted { return true }
            // No permission: Chromium swallows it (a 2nd Return sends); native apps get it now.
            return marked && isChromium(id)
        }
        if event.keyCode == 51 { // backspace
            sentence.clear()
            #if TYPING_LOG
            logTyping("delete", client.bundleIdentifier() ?? "?", word.isEmpty ? deletedText(client) : word.display(method))
            #endif
            guard !word.isEmpty else { afterDelete = true; return false }
            word.delete(method)
            // Direct mode, Delete just removes the last letter ("việt" -> "việ"): let the app delete it natively.
            if start != NSNotFound, !shownText.isEmpty, shown == shownText.utf16.count,
               word.display(method) == String(shownText.dropLast()) {
                shownText.removeLast()
                shown = shownText.utf16.count
                if word.isEmpty { reset(); afterDelete = true }
                return false
            }
            update(client)
            if word.isEmpty { reset() }
            return true
        }
        guard var s = event.characters, s.count == 1, var c = s.first, c.isASCII,
              c.isLetter || (method == .vni && c.isNumber && !word.isEmpty) else {
            if let c = event.characters?.first, event.characters?.count == 1 { sentence.other(c) } else { sentence.clear() }
            commit(client); return false // space, punctuation, enter, arrows… end the word
        }
        if word.isEmpty && autoCapitalize && capitalizeApps.contains(client.bundleIdentifier() ?? "") && sentenceStart(client) { s = s.uppercased(); c = s.first! }
        sentence.clear()
        if word.isEmpty { begin(client, resume: resume) }
        word.type(c, method)
        // Direct mode, key just adds itself at the end ("trướ" + "c"): let the app type it natively.
        // Telegram spends 3-6 ms on every insertText(replacementRange:) call; a plain key costs it nothing extra.
        // Not when auto-capitalized: the app would type the key's own lowercase letter.
        if start != NSNotFound, s == event.characters, shown == shownText.utf16.count, word.display(method) == shownText + s {
            shownText += s
            shown = shownText.utf16.count
            return false
        }
        update(client); return true
    }

    // First key of a word: pick direct or marked mode for this app.
    private func begin(_ client: IMKTextInput, resume: Bool) {
        let id = client.bundleIdentifier()
        let marked = isChromium(id) || id.map(markedApps.contains) == true
        let sel = marked ? noRange : client.selectedRange()
        start = sel.location
        shown = sel.location == NSNotFound ? 0 : sel.length // typing replaces a selection
        // Right after Delete: pick up the letters before the cursor as the word so far ("s|an" + "r" -> "sản").
        // Marked mode asks for the cursor only here; the first marked text then replaces those letters.
        let at = marked && resume ? client.selectedRange() : sel
        if resume, at.location != NSNotFound, at.length == 0, at.location > 0, let before = text(before: at.location, 8, client) {
            let prefix = String(before.reversed().prefix { $0.isLetter }.reversed())
            if !prefix.isEmpty {
                logTyping("resume", id ?? "?", prefix)
                word = Word(resuming: prefix, method)
                let n = prefix.utf16.count
                if marked { markedReplace = NSRange(location: at.location - n, length: n) }
                else { shownText = prefix; shown = n; start -= n }
            }
        }
        if let id, loggedModeApps.insert(id).inserted {
            log.notice("mode in \(id, privacy: .public): \(self.start == NSNotFound ? "marked" : "direct", privacy: .public)")
        }
    }

    // Direct mode: is the word still right before the cursor? If only our offset was stale, rebase it.
    private func wordAtCursor(_ client: IMKTextInput) -> Bool {
        let at = client.selectedRange().location
        if at == start + shown { return true }
        guard at != NSNotFound, at >= shown, text(before: at, shown, client) == shownText else { return false }
        logTyping("rebase", client.bundleIdentifier() ?? "?", word.raw, shownText)
        start = at - shown
        return true
    }

    // Up to `n` UTF-16 units of the document right before `at`.
    private func text(before at: Int, _ n: Int, _ client: IMKTextInput) -> String? {
        client.attributedSubstring(from: NSRange(location: max(0, at - n), length: min(at, n)))?.string
    }

    // Auto-capitalize: decide from the text before the cursor; apps that don't tell us fall back to the key history.
    private func sentenceStart(_ client: IMKTextInput) -> Bool {
        let at = client.selectedRange().location
        guard at != NSNotFound, let before = at == 0 ? "" : text(before: at, 8, client) else { return sentence.armed }
        return SentenceStart.starts(after: before, at: at)
    }

    // Typing log: the character a Delete with no word is about to remove ("" in marked mode).
    private func deletedText(_ client: IMKTextInput) -> String {
        #if TYPING_LOG
        let sel = client.selectedRange()
        if sel.location != NSNotFound, !isChromium(client.bundleIdentifier()) {
            if sel.length > 0 { return client.attributedSubstring(from: sel)?.string ?? "" }
            return text(before: sel.location, 2, client).flatMap { $0.last.map(String.init) } ?? ""
        }
        #endif
        return ""
    }

    private func reset() { word = Word(); markedStyle = nil; markedReplace = nil; start = NSNotFound; shown = 0; shownText = "" }

    // Direct mode: send only what changed, not the whole word. Most keys just add a letter
    // ("trướ" -> "trước" inserts "c"); rewriting the word on every key makes apps like Telegram
    // re-process it each time and typing feels slow.
    private func replaceShown(with s: String, _ client: IMKTextInput) {
        guard s != shownText else { return }
        let (range, text) = directEdit(shownText, length: shown, s)
        client.insertText(text, replacementRange: NSRange(location: start + range.location, length: range.length))
        shownText = s
        shown = s.utf16.count
    }

    private func update(_ client: IMKTextInput) {
        let s = word.display(method)
        if start != NSNotFound { replaceShown(with: s, client); return }
        let style = markedStyle ?? markedAttributes(client)
        markedStyle = style
        client.setMarkedText(NSAttributedString(string: s, attributes: style),
                             selectionRange: NSRange(location: s.utf16.count, length: 0), replacementRange: markedReplace ?? noRange)
        markedReplace = nil
    }

    // The word being typed must be drawn in the text field's own font: without a font attribute,
    // native apps (Telegram) draw it in a default font of another size, so the line shifts on every
    // key and again when the word is committed. Style = macOS's "converted text" mark (thin
    // underline), never a selection-like background. Looked up once per word.
    private func markedAttributes(_ client: IMKTextInput) -> [NSAttributedString.Key: Any] {
        var style = [NSAttributedString.Key: Any]()
        let range = NSRange(location: NSNotFound, length: 0)
        for (k, v) in mark(forStyle: kTSMHiliteConvertedText, at: range) ?? [:] {
            if let key = k.base as? NSAttributedString.Key { style[key] = v }
            else if let key = k.base as? String { style[NSAttributedString.Key(key)] = v }
        }
        let at = client.selectedRange().location
        var line = NSRect.zero
        if at != NSNotFound, let attrs = client.attributes(forCharacterIndex: max(at, 1) - 1, lineHeightRectangle: &line),
           let font = attrs[NSAttributedString.Key.font] ?? attrs[NSAttributedString.Key.font.rawValue] {
            style[.font] = font
        }
        style[.underlineStyle] = NSUnderlineStyle.single.rawValue
        style[.backgroundColor] = nil
        if let id = client.bundleIdentifier(), loggedFontApps.insert(id).inserted {
            log.notice("marked font in \(id, privacy: .public): \(String(describing: style[.font]), privacy: .public)")
        }
        return style
    }

    // Word end: insert the decided text (Vietnamese, English, or keys as typed).
    /// True when it wrote to the document (always in marked mode; in direct mode only if the text changed).
    @discardableResult
    private func commit(_ client: IMKTextInput) -> Bool {
        guard !word.isEmpty else { return false }
        // Switching apps after a click or mouse edit: the word moved, don't write at its old offset.
        if start != NSNotFound, !wordAtCursor(client) { reset(); return false }
        var final = word.commit(method)
        logTyping("word", client.bundleIdentifier() ?? "?", method.rawValue, word.raw, final)
        if macrosOn { final = Macros.expand(final, Macros.table) ?? final }
        if let id = client.bundleIdentifier() { cursorMisses[id] = 0 } // only back-to-back misses count
        let wrote = start == NSNotFound || final != shownText
        if start == NSNotFound {
            client.insertText(final, replacementRange: noRange)
        } else {
            replaceShown(with: final, client)
        }
        reset()
        return wrote
    }

    // Direct mode needs no commit: the word is already in the text. JetBrains IDEs ask after every
    // key, which would end each word at its first letter; a real cursor move resets it in handle().
    override func commitComposition(_ sender: Any!) {
        if start == NSNotFound, let c = sender as? IMKTextInput { commit(c) }
    }

    override func deactivateServer(_ sender: Any!) {
        if let c = sender as? IMKTextInput { commit(c) }
        super.deactivateServer(sender)
    }

    override func menu() -> NSMenu! {
        let m = NSMenu()
        let cap = NSMenuItem(title: "Viết hoa đầu câu", action: #selector(toggleAutoCapitalize), keyEquivalent: "")
        cap.state = autoCapitalize ? .on : .off
        m.addItem(cap)
        let mac = NSMenuItem(title: "Gõ tắt", action: #selector(toggleMacros), keyEquivalent: "")
        mac.state = macrosOn ? .on : .off
        m.addItem(mac)
        m.addItem(NSMenuItem(title: "Bảng gõ tắt…", action: #selector(showMacros), keyEquivalent: ""))
        m.addItem(.separator())
        for (title, sel, meth) in [("Telex", #selector(selectTelex), Method.telex), ("VNI", #selector(selectVNI), .vni)] {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            item.state = method == meth ? .on : .off
            m.addItem(item)
        }
        return m
    }

    @objc func toggleAutoCapitalize(_ sender: Any?) { autoCapitalize.toggle() }
    @objc func toggleMacros(_ sender: Any?) { macrosOn.toggle() }
    @objc func showMacros(_ sender: Any?) { MacrosWindow.show() }
    @objc func selectTelex(_ sender: Any?) { method = .telex }
    @objc func selectVNI(_ sender: Any?) { method = .vni }
}
