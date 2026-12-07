import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// "Read Last Reply" (⌃⌥L): reads what came back in the front window since
/// the user last sent a message there, in any app: a terminal running an AI
/// CLI, a chat in the browser, a VS Code panel.
///
/// Nothing here knows about any particular app. When the user presses Return
/// after typing (or pasting, which is how dictation apps insert text), Hearby
/// keeps a copy of the window's text. ⌃⌥L reads the window again and speaks
/// only the lines that are new since that copy, which is the reply. The copy
/// is replaced only by the next message sent, so ⌃⌥L keeps reading the whole
/// latest reply however long the conversation gets.
///
/// Limits worth knowing:
/// - Text comes from the Accessibility API. Apps that draw their text as an
///   image (VS Code's terminal with screen reader support off) expose nothing.
/// - Output that appears within a few milliseconds of Return (a fast shell
///   command) can land in the copy and so is not counted as new.
/// - A full-screen terminal app shows only one screen, so a reply longer than
///   the window is cut to what is visible.
@MainActor
enum ReplyReader {
    static let enabledKey = "listenForReplies"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    static func readLastReply() async {
        let speech = SpeechController.shared
        guard Permissions.shared.isTrusted else {
            if Permissions.shared.hasPrompted { WelcomeWindow.show() } else { Permissions.shared.requestAccess() }
            speech.statusMessage = "Read Last Reply needs Accessibility access."
            return
        }
        guard isEnabled else {
            await tell("Turn on Listen for replies in the Hearby menu first.")
            return
        }
        guard let pid = FrontmostApp.shared.current?.processIdentifier else { return }

        let outcome = await ReplyWatcher.shared.latestReply(pid: pid)
        switch outcome {
        case .reply(let text):
            await speech.speak(text)
        case .noMessageSent:
            await tell("Hearby hasn't seen you send a message in this window yet.")
        case .noReply:
            await tell("Nothing new since your last message.")
        case .unreadable:
            await tell("Hearby can't read the text in this window.")
        }
    }

    /// Spoken as well as shown: the menu is closed when the hotkey is used,
    /// and the user is listening, not looking.
    private static func tell(_ message: String) async {
        await SpeechController.shared.speak(message)
        SpeechController.shared.statusMessage = message
    }
}

/// Watches for messages being sent and keeps a copy of each window's text
/// as it was at that moment.
///
/// Accessibility calls go to a background queue: reading a long terminal
/// scrollback or walking a web page can take a moment, and the main thread
/// draws the reader and the speaking indicator.
final class ReplyWatcher: @unchecked Sendable {
    static let shared = ReplyWatcher()

    enum Outcome { case reply(String), noMessageSent, noReply, unreadable }

    private struct Snapshot {
        let scope: WindowText.Scope
        let text: String
        let taken: Date
    }

    private let queue = DispatchQueue(label: "app.hearby.replies", qos: .userInitiated)
    /// Touched only on `queue`.
    private var snapshots: [Snapshot] = []
    private static let maxSnapshots = 24

    // Main thread only.
    private var tap: CFMachPort?
    private var trustTimer: Timer?
    private var typedSinceSend = 0
    private var pastedSinceSend = false
    private var pasteboardCount = NSPasteboard.general.changeCount
    private var accessibilityAsked: Set<pid_t> = []

    /// Keys are watched with an event tap rather than a global NSEvent
    /// monitor because a tap sees Return before the app does. A monitor
    /// hears it afterwards, and by then a terminal app such as Claude Code
    /// is already erasing and redrawing the bottom of its screen: a copy
    /// taken mid-redraw lacked the end of the previous reply, which was then
    /// read again as if it were new.
    ///
    /// A tap needs the Accessibility grant, so it is added only once the
    /// grant is there.
    @MainActor
    func start() {
        guard tap == nil else { return }
        guard AXIsProcessTrusted(), installTap() else {
            guard trustTimer == nil else { return }
            trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
                Task { @MainActor in
                    guard AXIsProcessTrusted() else { return }
                    self.trustTimer?.invalidate()
                    self.trustTimer = nil
                    self.start()
                }
            }
            return
        }
    }

    @MainActor
    private func installTap() -> Bool {
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let watcher = Unmanaged<ReplyWatcher>.fromOpaque(refcon).takeUnretainedValue()
                MainActor.assumeIsolated {
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        if let tap = watcher.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                    } else if type == .keyDown {
                        watcher.handle(event)
                    }
                }
                // Always passed on unchanged: Hearby only looks.
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            NSLog("Hearby: could not watch for sent messages (event tap refused)")
            return false
        }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        return true
    }

    @MainActor
    private func handle(_ event: CGEvent) {
        guard ReplyReader.isEnabled,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier
        else { return }

        if !accessibilityAsked.contains(pid) {
            accessibilityAsked.insert(pid)
            queue.async { WindowText.enableAccessibility(pid: pid) }
        }

        let flags = event.flags
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        if keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter {
            // Shift-Return and Option-Return add a line in most chat boxes;
            // plain Return and ⌘Return send.
            guard !flags.contains(.maskShift), !flags.contains(.maskAlternate),
                  !flags.contains(.maskControl) else { return }
            let count = NSPasteboard.general.changeCount
            // Return that sends nothing typed (choosing a menu item, approving
            // a prompt) must not move the start of the reply.
            let sentSomething = typedSinceSend >= 2 || pastedSinceSend || count != pasteboardCount
            typedSinceSend = 0
            pastedSinceSend = false
            pasteboardCount = count
            // Synchronous on purpose: the app gets this Return only after the
            // copy is taken, so the copy is the window exactly as it was
            // before sending. The app is idle, waiting for this key, so it
            // answers quickly; the short timeout bounds the delay if not.
            if sentSomething { queue.sync { self.capture(pid: pid) } }
            return
        }

        if flags.contains(.maskCommand) {
            if keyCode == kVK_ANSI_V { pastedSinceSend = true }
            return
        }
        guard !flags.contains(.maskControl), let characters = NSEvent(cgEvent: event)?.characters
        else { return }
        let printable = characters.unicodeScalars.contains {
            !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
        }
        if printable { typedSinceSend += 1 }
    }

    /// Runs on `queue`.
    private func capture(pid: pid_t) {
        guard let scope = WindowText.focusedScope(pid: pid, timeout: 0.5),
              let text = WindowText.text(of: scope)
        else { return }
        snapshots.removeAll { CFEqual($0.scope.element, scope.element) }
        snapshots.append(Snapshot(scope: scope, text: text, taken: Date()))
        if snapshots.count > Self.maxSnapshots { snapshots.removeFirst() }
        ReplyDebugLog.note("sent: pid=\(pid) kind=\(scope.kind) chars=\(text.count)")
    }

    func latestReply(pid: pid_t) async -> Outcome {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.findReply(pid: pid)) }
        }
    }

    /// Runs on `queue`.
    private func findReply(pid: pid_t) -> Outcome {
        let outcome = findReplyUnlogged(pid: pid)
        if case .reply = outcome {} else { ReplyDebugLog.note("hotkey: pid=\(pid) outcome=\(outcome)") }
        return outcome
    }

    private func findReplyUnlogged(pid: pid_t) -> Outcome {
        WindowText.enableAccessibility(pid: pid)
        guard let scope = WindowText.focusedScope(pid: pid) else { return .unreadable }
        // The same text area or page first. Failing that, the last message
        // sent anywhere in this window: focus may have moved to another part
        // of it since.
        let snapshot = snapshots.last { CFEqual($0.scope.element, scope.element) }
            ?? snapshots.last {
                $0.scope.pid == pid && $0.scope.window != nil && scope.window != nil
                    && CFEqual($0.scope.window!, scope.window!)
            }
        guard let snapshot else { return .noMessageSent }
        guard let now = WindowText.text(of: snapshot.scope) else { return .unreadable }
        let reply = ReplyExtractor.reply(before: snapshot.text, after: now)
        ReplyDebugLog.dump(kind: snapshot.scope.kind, before: snapshot.text, after: now, reply: reply)
        guard let reply else { return .noReply }
        return .reply(reply)
    }
}

/// Off unless `defaults write app.hearby.Hearby debugReplyLog -bool true`.
/// Then each send and each ⌃⌥L is noted in ~/Library/Logs/Hearby/replies/,
/// with the window text before and after and the reply found, so a wrong
/// reading can be traced without listening. It holds window contents, so it
/// is for testing only.
enum ReplyDebugLog {
    private static var folder: URL? {
        guard UserDefaults.standard.bool(forKey: "debugReplyLog") else { return nil }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Hearby/replies", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func note(_ line: String) {
        guard let folder else { return }
        let url = folder.appendingPathComponent("log.txt")
        let entry = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(entry.utf8))
            try? handle.close()
        } else {
            try? entry.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    static func dump(kind: WindowText.Scope.Kind, before: String, after: String, reply: String?) {
        guard let folder else { return }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        try? before.write(to: folder.appendingPathComponent("\(stamp)-before.txt"), atomically: true, encoding: .utf8)
        try? after.write(to: folder.appendingPathComponent("\(stamp)-after.txt"), atomically: true, encoding: .utf8)
        let spoken = reply.map(SpeechTextCleaner.clean) ?? "(nothing new)"
        try? spoken.write(to: folder.appendingPathComponent("\(stamp)-reply.txt"), atomically: true, encoding: .utf8)
        note("hotkey: kind=\(kind) before=\(before.count) after=\(after.count) reply=\(reply?.count ?? 0) files=\(stamp)-*")
    }
}

/// Reads text out of other apps through the Accessibility API.
enum WindowText {
    struct Scope {
        enum Kind { case terminal, xterm, web, window }
        let element: AXUIElement
        let window: AXUIElement?
        let pid: pid_t
        let kind: Kind
    }

    /// Terminals whose focused text area holds the whole scrollback.
    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm", "dev.warp.Warp-Stable",
    ]

    /// Chromium and Electron apps (Chrome, VS Code, Cursor, Slack) build
    /// their accessibility tree only when asked to; this asks. Other apps
    /// ignore the attribute.
    static func enableAccessibility(pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    /// The part of the front window a conversation lives in: a terminal's
    /// text area, an xterm.js terminal (VS Code, Cursor), the web page or
    /// webview around the focused field, or else the whole window.
    static func focusedScope(pid: pid_t, timeout: Float = 2) -> Scope? {
        // Set on the system-wide element, this is the timeout for every
        // element, including the ones found from `app` below.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), timeout)
        let app = AXUIElementCreateApplication(pid)
        let window: AXUIElement? = element(app, kAXFocusedWindowAttribute)
        guard let focused: AXUIElement = element(app, kAXFocusedUIElementAttribute) else {
            return window.map { Scope(element: $0, window: $0, pid: pid, kind: .window) }
        }
        // Never copy what is typed into a password field.
        if string(focused, kAXSubroleAttribute) == kAXSecureTextFieldSubrole { return nil }

        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        if string(focused, kAXRoleAttribute) == kAXTextAreaRole,
           let value = string(focused, kAXValueAttribute),
           terminals.contains(bundleID) || value.count > 2000
        {
            return Scope(element: focused, window: window, pid: pid, kind: .terminal)
        }

        var node: AXUIElement? = focused
        var webArea: AXUIElement?
        for _ in 0..<80 {
            guard let current = node else { break }
            if let classes: [String] = value(current, "AXDOMClassList"), classes.contains("xterm") {
                return Scope(element: current, window: window, pid: pid, kind: .xterm)
            }
            if webArea == nil, string(current, kAXRoleAttribute) == "AXWebArea" { webArea = current }
            node = element(current, kAXParentAttribute)
        }
        if let webArea { return Scope(element: webArea, window: window, pid: pid, kind: .web) }
        return window.map { Scope(element: $0, window: $0, pid: pid, kind: .window) }
    }

    static func text(of scope: Scope) -> String? {
        let text: String?
        switch scope.kind {
        case .terminal:
            text = string(scope.element, kAXValueAttribute)
        case .xterm, .web, .window:
            // One call for the whole page where the app supports it (WebKit
            // and Chromium do); walking the tree element by element otherwise.
            text = markedText(scope.element) ?? walk(scope.element)
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private static func markedText(_ element: AXUIElement) -> String? {
        var range: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, "AXTextMarkerRangeForUIElement" as CFString, element, &range) == .success,
            let range
        else { return nil }
        var text: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, "AXStringForTextMarkerRange" as CFString, range, &text) == .success
        else { return nil }
        let string = text as? String
        return string?.isEmpty == false ? string : nil
    }

    /// Text runs inside one block stay on one line (a link in a sentence is
    /// its own element); blocks go on lines of their own.
    private static func walk(_ root: AXUIElement) -> String? {
        let deadline = Date().addingTimeInterval(1.5)
        var budget = 8000
        let inline: Set<String> = [kAXStaticTextRole, "AXLink"]

        func visit(_ node: AXUIElement, depth: Int) -> String {
            budget -= 1
            guard budget > 0, depth < 60, Date() < deadline else { return "" }
            let role = string(node, kAXRoleAttribute) ?? ""
            if role == kAXStaticTextRole || role == kAXTextAreaRole || role == kAXTextFieldRole {
                return string(node, kAXValueAttribute) ?? ""
            }
            let children: [AXUIElement] = value(node, kAXChildrenAttribute) ?? []
            var out = ""
            for child in children {
                let part = visit(child, depth: depth + 1)
                guard !part.isEmpty else { continue }
                let childRole = string(child, kAXRoleAttribute) ?? ""
                if !out.isEmpty, !inline.contains(childRole) { out += "\n" }
                out += part
                if !inline.contains(childRole) { out += "\n" }
            }
            return out
        }
        let text = visit(root, depth: 0)
        return text.isEmpty ? nil : text
    }

    // MARK: - Accessibility helpers

    private static func value<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
        return raw as? T
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        value(element, attribute)
    }

    private static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID()
        else { return nil }
        return (raw as! AXUIElement)
    }
}

/// Works out the reply from two copies of a window's text: one taken when the
/// user sent their message, one taken now.
///
/// It is a line diff. Lines that were there before (the conversation so far,
/// the input box, the status bar) are matched and skipped; lines that are
/// new are the reply. Lines are compared with box drawing and spacing
/// removed, because a terminal redraws its input box after sending and
/// `│ > fix the bug │` comes back as `> fix the bug`.
enum ReplyExtractor {
    /// Above this many changed lines on either side the diff gets slow, and
    /// the window has been redrawn so thoroughly that nothing matches anyway.
    private static let maxDiffLines = 6000

    static func reply(before: String, after: String) -> String? {
        let old = lines(before)
        let new = lines(after)
        let oldKeys = old.map(key)
        let newKeys = new.map(key)

        // Cheap first: the shared top (earlier conversation) and bottom.
        var prefix = 0
        while prefix < oldKeys.count, prefix < newKeys.count, oldKeys[prefix] == newKeys[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < oldKeys.count - prefix, suffix < newKeys.count - prefix,
              oldKeys[oldKeys.count - 1 - suffix] == newKeys[newKeys.count - 1 - suffix] { suffix += 1 }
        let oldMiddle = Array(oldKeys[prefix..<(oldKeys.count - suffix)])
        let newMiddle = Array(newKeys[prefix..<(newKeys.count - suffix)])

        var inserted = Set<Int>()
        /// Old lines that are gone, to recognise a status bar that changed.
        var removedLines: [String] = []
        if oldMiddle.count > maxDiffLines || newMiddle.count > maxDiffLines {
            inserted = Set(prefix..<(newKeys.count - suffix))
        } else {
            let changes = newMiddle.difference(from: oldMiddle)
            // A line removed in one place and inserted in another moved: the
            // message leaving the input box for the conversation, or the box
            // ending up under the reply. Moved lines are not new.
            var removed: [String: Int] = [:]
            for case .remove(_, let key, _) in changes {
                removed[key, default: 0] += 1
                removedLines.append(key)
            }
            for case .insert(let offset, let key, _) in changes {
                if let count = removed[key], count > 0 {
                    removed[key] = count - 1
                } else {
                    inserted.insert(prefix + offset)
                }
            }
        }

        // The message being sent sat in the input box at the bottom of the
        // old copy. Where it appears in the conversation, the reply starts
        // after it; new lines above it are the window redrawing itself (the
        // end of the previous reply, a "done" line). Only the first lines of
        // the changed part are searched, so a reply that quotes the question
        // further down is not cut there.
        let bottom = compact(old.suffix(12).joined())
        if !bottom.isEmpty {
            func wasInInputBox(_ index: Int) -> Bool {
                let c = compact(new[index])
                return c.count >= 6 && bottom.contains(c)
            }
            // The first run of such lines is the message (it may wrap onto
            // several). Later matches are the input box's own furniture,
            // such as a placeholder, under the reply.
            let searchEnd = min(prefix + 30, new.count - suffix)
            if prefix < searchEnd, var messageEnd = (prefix..<searchEnd).first(where: wasInInputBox) {
                while messageEnd + 1 < searchEnd,
                      newKeys[messageEnd + 1].isEmpty || wasInInputBox(messageEnd + 1)
                {
                    messageEnd += 1
                }
                inserted = inserted.filter { $0 > messageEnd }
            }
        }

        // Runs of new lines. A blank line inside the reply can match an old
        // blank line and split it, so runs separated only by blank lines
        // are one.
        var hunks: [[Int]] = []
        var current: [Int] = []
        for index in new.indices {
            if inserted.contains(index) {
                current.append(index)
            } else if newKeys[index].isEmpty, !current.isEmpty {
                current.append(index) // keeps the paragraph break
            } else if !current.isEmpty {
                hunks.append(current)
                current = []
            }
        }
        if !current.isEmpty { hunks.append(current) }
        // Blank lines and bare marks (an emptied `>` prompt) at either end
        // belong to the window, not to the reply.
        hunks = hunks.compactMap { hunk in
            var hunk = hunk[...]
            while let first = hunk.first, Self.words(of: newKeys[first]) == 0 { hunk.removeFirst() }
            while let last = hunk.last, Self.words(of: newKeys[last]) == 0 { hunk.removeLast() }
            return hunk.isEmpty ? nil : Array(hunk)
        }

        func wordCount(_ hunk: [Int]) -> Int {
            hunk.reduce(0) { $0 + Self.words(of: newKeys[$1]) }
        }
        guard let largest = hunks.indices.max(by: { wordCount(hunks[$0]) < wordCount(hunks[$1]) }) else { return nil }
        let kept = hunks.indices.filter { index in
            let hunk = hunks[index]
            guard wordCount(hunk) >= 3 || index == largest else { return false }
            // A line or two under the reply that differ only slightly from a
            // line that is gone are a status bar that changed (a token
            // count, a timer), not reply.
            let nonBlank = hunk.filter { Self.words(of: newKeys[$0]) > 0 }
            if index > largest, nonBlank.count <= 2,
               nonBlank.allSatisfy({ line in removedLines.contains { similar($0, newKeys[line]) } })
            {
                return false
            }
            return true
        }

        var replyLines = kept.flatMap { hunks[$0] + [-1] }
            .map { $0 < 0 ? "" : new[$0] }
        replyLines = dropEcho(replyLines, before: before)
        replyLines = dropToolCalls(replyLines)

        let text = replyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.words(of: text) == 0 ? nil : text
    }

    /// Half or more of the words in common, numbers ignored:
    /// `Context left: 40%` and `Context left: 38%` are the same line changing.
    private static func similar(_ a: String, _ b: String) -> Bool {
        func tokens(_ s: String) -> Set<String> {
            Set(s.lowercased().split(separator: " ").map { String($0.filter(\.isLetter)) }.filter { !$0.isEmpty })
        }
        let x = tokens(a), y = tokens(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        return Double(x.intersection(y).count) / Double(x.union(y).count) >= 0.5
    }

    /// The user's own message comes back as new when the app re-wraps it in
    /// the conversation (narrower or wider than in the input box). It was
    /// already in the window when it was sent, so leading lines found in the
    /// old copy's last few thousand characters are the message, not reply.
    private static func dropEcho(_ lines: [String], before: String) -> [String] {
        let tail = String(compact(before).suffix(4000))
        var start = 0
        for (index, line) in lines.enumerated() {
            let c = compact(line)
            if c.isEmpty { start = index + 1; continue }
            guard tail.contains(c), c.count >= 6 || index == start else { break }
            start = index + 1
        }
        return Array(lines[start...])
    }

    /// Claude Code shows each tool it runs as `⏺ Bash(git status)`, its
    /// output under `⎿`. The command can run over several lines and the
    /// output can hold blank and unindented lines, so everything from the
    /// tool line on is skipped until the next `⏺` line that is not another
    /// tool: that is where Claude's own words resume. A `⎿` with no tool line
    /// above it starts the same skip.
    private static func dropToolCalls(_ lines: [String]) -> [String] {
        var out: [String] = []
        var inTool = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let whole = NSRange(trimmed.startIndex..., in: trimmed)
            if toolCall.firstMatch(in: trimmed, range: whole) != nil || trimmed.hasPrefix("⎿") {
                inTool = true
                continue
            }
            if inTool {
                guard trimmed.hasPrefix("⏺") else { continue }
                inTool = false
            }
            if progressLine.firstMatch(in: trimmed, range: whole) != nil { continue }
            out.append(line)
        }
        return out
    }

    /// `⏺ Bash(`, `⏺ Update(`, `⏺ claude-artifacts - publish_files (MCP)(`.
    private static let toolCall = try! NSRegularExpression(pattern: #"^⏺\s*[\w.:-]+( - [\w.:-]+)?( \(MCP\))?\("#)
    /// Claude Code's working indicator and timer. It erases them from the
    /// screen, but a copy can stay in the terminal's scrollback, where
    /// Accessibility still reads it:
    /// "✶ Moseying… (12s · ↓ 345 tokens · esc to interrupt)",
    /// "Worked for 6s · done 1:38 PM", "Sautéed for 1m 12s".
    private static let progressLine = try! NSRegularExpression(pattern: [
        #"^\W*\p{Lu}\p{Ll}+ for (\d+h ?)?(\d+m ?)?\d+s\s*(·.*)?$"#,
        #"^\W*\p{Lu}\p{Ll}+…\s*(\(.*)?$"#,
        #"[↑↓]\s*[\d.,]+k?\s*tokens\b"#,
        #"\besc to interrupt\b"#,
    ].joined(separator: "|"))

    private static func lines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { line in
                var line = line
                while let last = line.last, last.isWhitespace { line.removeLast() }
                return line
            }
    }

    /// How a line is compared: no box drawing, spacing collapsed.
    static func key(_ line: String) -> String {
        let kept = line.unicodeScalars.filter { !isFrame($0) }
        return String(String.UnicodeScalarView(kept))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Letters and digits only. Wrapping, frames and prompt marks differ
    /// between the input box and the conversation; the words do not.
    private static func compact(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }))
    }

    private static func isFrame(_ scalar: Unicode.Scalar) -> Bool {
        (0x2500...0x259F).contains(scalar.value)
    }

    private static func words(of text: String) -> Int {
        text.split { !$0.isLetter && !$0.isNumber }.count
    }
}
