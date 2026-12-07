import AppKit
import WebKit
import os

/// "Read This Page" (⌃⌥R): simplifies the browser's front tab the way
/// Firefox's Reader View does, with Mozilla's Readability bundled in the app,
/// and reads the article aloud in the reader window (ReaderWindow.swift).
///
/// Two ways in, best first:
/// 1. Run Readability inside the user's own tab over Apple Events. That sees
///    exactly what they see, logged-in and paywalled pages included, but every
///    browser keeps it off until "Allow JavaScript from Apple Events" is on.
/// 2. Ask the browser only for the tab's address and load it in a private,
///    off-screen web view. No setting needed, but that view has none of the
///    user's cookies, so a page behind a login comes back empty or partial.
///
/// Both need the Automation grant ("Hearby wants to control Safari"), which
/// macOS asks for on the first Apple Event to each browser.
@MainActor
enum PageReader {
    /// Shorter than this after simplifying is a login wall, a cookie banner
    /// or an app page, not an article.
    static let minimumArticleLength = 200

    /// `log show --predicate 'subsystem == "app.hearby"' --info` shows how a
    /// read went: which path was taken and why it gave up.
    static let log = Logger(subsystem: "app.hearby", category: "PageReader")

    static func readFrontPage() async {
        let speech = SpeechController.shared
        guard let app = FrontmostApp.shared.current,
              let browser = Browser.matching(bundleID: app.bundleIdentifier)
        else {
            showFailure("Open the page in Safari or Chrome, then press ⌃⌥R.")
            return
        }

        log.notice("Reading the front page of \(browser.name, privacy: .public)")
        let token = speech.beginPreparing()
        let outcome = await extract(from: browser)
        // Stopped, or something else started speaking, while the page loaded.
        guard speech.isPreparing(token) else {
            log.notice("Stopped while the page was loading")
            return
        }
        switch outcome {
        case .success(let article):
            log.notice("Article found: \(article.sentences.count) sentences in \(article.blocks.count) blocks")
            ReaderWindow.show(article)
            ReaderModel.shared.play(from: 0)
        case .failure(let failure):
            log.error("Gave up: \(failure.message, privacy: .public)")
            speech.stop()
            showFailure(failure.message)
        }
    }

    /// An alert, not just the menu's status line: after "Getting ready…"
    /// the popover is closed, so a message only there looks like Hearby
    /// silently gave up.
    private static func showFailure(_ message: String) {
        SpeechController.shared.statusMessage = message
        let alert = NSAlert()
        alert.messageText = "Hearby can't read this page"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    struct Failure: Error {
        let message: String
    }

    private static func extract(from browser: Browser) async -> Result<ReaderArticle, Failure> {
        guard let script = extractionScript else {
            return .failure(Failure(message: "Hearby is missing its page reader. Reinstall Hearby."))
        }

        // 1. Inside the user's own tab.
        switch await AppleScript.runInBackground(browser.runJavaScript(script)) {
        case .success(let json):
            // Readability saw the real page, so the off-screen copy can only
            // do worse.
            return article(from: json, browser: browser, inUsersTab: true)
        case .failure(let error) where error.isNotPermitted:
            return .failure(notPermitted(browser))
        case .failure(let error):
            // JavaScript from Apple Events is off; load the page ourselves.
            log.notice("In-tab read failed (\(error.number)): \(error.message, privacy: .public)")
        }

        // 2. In a private off-screen copy of the page.
        let address: String
        switch await AppleScript.runInBackground(browser.frontTabURL) {
        case .success(let value):
            address = value ?? ""
        case .failure(let error) where error.isNotPermitted:
            return .failure(notPermitted(browser))
        case .failure(let error):
            return .failure(Failure(message: "\(browser.name) didn't say which page is open: \(error.message)"))
        }
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased())
        else {
            return .failure(Failure(message: "Hearby can only read web pages, not this tab."))
        }
        showSettingTipOnce(for: browser)
        log.notice("Loading an off-screen copy of \(url.host ?? "the page", privacy: .public)")
        do {
            let json = try await OffscreenPage().extract(url, script: script)
            log.notice("Off-screen result: \(json?.prefix(200) ?? "nothing", privacy: .public)")
            return article(from: json, browser: browser, inUsersTab: false)
        } catch {
            return .failure(Failure(message: "Couldn't load the page: \(error.localizedDescription)"))
        }
    }

    private struct Extracted: Decodable {
        struct Block: Decodable {
            let k: String
            let t: String
        }
        let title: String?
        let text: String?
        let blocks: [Block]?
        let error: String?
    }

    private static func article(from json: String?, browser: Browser, inUsersTab: Bool)
        -> Result<ReaderArticle, Failure>
    {
        let extracted = json.flatMap { try? JSONDecoder().decode(Extracted.self, from: Data($0.utf8)) }
        let body = extracted?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard extracted?.error == nil, body.count >= minimumArticleLength else {
            var message = "Hearby couldn't find an article on this page. "
                + "Select the text you want and press ⌃⌥S instead."
            if !inUsersTab {
                message += " If the page needs you to be logged in, turn on \(browser.javaScriptSetting)."
            }
            return .failure(Failure(message: message))
        }
        let title = extracted?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Each block as the page had it, so the reader keeps the paragraphs.
        let blocks = extracted?.blocks?.map { (k: $0.k, t: $0.t) }
            ?? body.components(separatedBy: "\n\n").map { (k: "p", t: $0) }
        return .success(ReaderArticle(title: title, source: browser.name, pageBlocks: blocks))
    }

    private static func notPermitted(_ browser: Browser) -> Failure {
        Failure(message: "Hearby isn't allowed to ask \(browser.name) for the page. Turn on "
            + "\(browser.name) under Hearby in System Settings → Privacy & Security → Automation.")
    }

    /// Readability plus the text builder, as one expression that evaluates to
    /// a JSON string. Wrapped in a function so neither leaks globals into the
    /// user's page; `module` is shadowed because Readability.js exports
    /// itself through it when a page happens to define one.
    static let extractionScript: String? = {
        guard let readability = resource("Readability"), let extract = resource("PageExtract")
        else { return nil }
        return "(function () { var module;\n\(readability)\n\(extract)\n})()"
    }()

    private static func resource(_ name: String) -> String? {
        Bundle.main.url(forResource: name, withExtension: "js")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    /// The off-screen copy can't see logged-in pages. Say so once per browser
    /// instead of leaving the user to wonder why some pages read and others
    /// don't.
    private static func showSettingTipOnce(for browser: Browser) {
        let key = "pageReaderTipShown.\(browser.bundleID)"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)

        let alert = NSAlert()
        alert.messageText = "Reading pages you're logged in to"
        alert.informativeText = "Hearby will load this page on its own, which works for most "
            + "public articles. To read pages you're logged in to, or that are behind a "
            + "paywall you subscribe to, turn on \(browser.javaScriptSetting)."
        alert.addButton(withTitle: "Read the Page")
        // A menu-bar app's alert opens behind the browser unless it activates.
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

/// A browser Hearby knows how to script. Chromium browsers share Chrome's
/// AppleScript dictionary.
struct Browser: Equatable {
    let bundleID: String
    let name: String
    let isSafari: Bool

    static let known: [Browser] = [
        Browser(bundleID: "com.apple.Safari", name: "Safari", isSafari: true),
        Browser(bundleID: "com.apple.SafariTechnologyPreview", name: "Safari Technology Preview", isSafari: true),
        Browser(bundleID: "com.google.Chrome", name: "Chrome", isSafari: false),
        Browser(bundleID: "com.google.Chrome.beta", name: "Chrome Beta", isSafari: false),
        Browser(bundleID: "com.microsoft.edgemac", name: "Edge", isSafari: false),
        Browser(bundleID: "com.brave.Browser", name: "Brave", isSafari: false),
        Browser(bundleID: "company.thebrowser.Browser", name: "Arc", isSafari: false),
        Browser(bundleID: "com.vivaldi.Vivaldi", name: "Vivaldi", isSafari: false),
    ]

    static func matching(bundleID: String?) -> Browser? {
        known.first { $0.bundleID == bundleID }
    }

    var frontTabURL: String {
        let tab = isSafari ? "current tab of front window" : "active tab of front window"
        return "tell application id \(AppleScript.literal(bundleID)) to return URL of \(tab)"
    }

    func runJavaScript(_ source: String) -> String {
        let js = AppleScript.literal(source)
        return isSafari
            ? "tell application id \(AppleScript.literal(bundleID)) to return do JavaScript \(js) in current tab of front window"
            : "tell application id \(AppleScript.literal(bundleID)) to tell active tab of front window to return execute javascript \(js)"
    }

    /// Where the user turns on in-tab reading, phrased to follow "turn on".
    var javaScriptSetting: String {
        isSafari
            ? "Develop → Allow JavaScript from Apple Events in \(name) (if there's no Develop "
                + "menu, first turn on Settings → Advanced → Show features for web developers)"
            : "View → Developer → Allow JavaScript from Apple Events in \(name)"
    }
}

enum AppleScript {
    struct Failure: Error {
        let number: Int
        let message: String

        /// errAEEventNotPermitted: Automation for this app is off, or the
        /// user said no to the prompt.
        var isNotPermitted: Bool { number == -1743 }
    }

    /// A string literal for AppleScript source. Only the backslash and the
    /// double quote are special inside one; newlines may appear as they are.
    static func literal(_ string: String) -> String {
        let escaped = string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// Off the main thread: the call waits while the browser runs
    /// Readability, and on the first use while the Automation prompt is up.
    static func runInBackground(_ source: String) async -> Result<String?, Failure> {
        await Task.detached(priority: .userInitiated) { run(source) }.value
    }

    /// Each call compiles and runs its own script, so nothing is shared
    /// between threads.
    static func run(_ source: String) -> Result<String?, Failure> {
        guard let script = NSAppleScript(source: source) else {
            return .failure(Failure(number: 0, message: "The script didn't compile."))
        }
        var info: NSDictionary?
        let result = script.executeAndReturnError(&info)
        if let info {
            return .failure(Failure(
                number: info[NSAppleScript.errorNumber] as? Int ?? 0,
                message: info[NSAppleScript.errorMessage] as? String ?? "Unknown error."))
        }
        return .success(result.stringValue)
    }
}

/// The app that was in front before Hearby. Clicking the menu bar item can
/// make Hearby itself frontmost, and "this page" still means the browser's.
@MainActor
final class FrontmostApp {
    static let shared = FrontmostApp()

    private var last: NSRunningApplication?
    private var observer: NSObjectProtocol?

    func start() {
        guard observer == nil else { return }
        remember(NSWorkspace.shared.frontmostApplication)
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in self.remember(app) }
        }
    }

    var current: NSRunningApplication? {
        let front = NSWorkspace.shared.frontmostApplication
        return front?.bundleIdentifier == Bundle.main.bundleIdentifier ? last : front
    }

    private func remember(_ app: NSRunningApplication?) {
        guard let app, app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        last = app
    }
}

/// Loads a page in a private web view nobody sees and runs the extraction
/// script once it has rendered.
@MainActor
private final class OffscreenPage: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private var loaded: CheckedContinuation<Void, Error>?

    /// Long enough for a slow news site, short enough that ⌃⌥R doesn't seem
    /// to have been ignored.
    private static let timeout: UInt64 = 20_000_000_000
    /// Pages that build their article in JavaScript are often still doing
    /// so when the load event fires.
    private static let renderDelay: UInt64 = 1_000_000_000

    override init() {
        let configuration = WKWebViewConfiguration()
        // Nothing from this visit is kept: no cookies, no cache.
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        // Some sites serve a cut-down page to a user agent without a Safari
        // version in it.
        configuration.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        // A view that is never on screen never draws a frame, so
        // requestAnimationFrame callbacks never run. React 19 reveals
        // streamed content (Next.js article bodies among it) in one, and the
        // page would stay at its loading placeholder. A timer stands in.
        configuration.userContentController.addUserScript(WKUserScript(
            source: """
                window.requestAnimationFrame = function (cb) {
                  return setTimeout(function () { cb(performance.now()); }, 16);
                };
                window.cancelAnimationFrame = function (id) { clearTimeout(id); };
                """,
            injectionTime: .atDocumentStart, forMainFrameOnly: false))
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 900), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
    }

    func extract(_ url: URL, script: String) async throws -> String? {
        let timeout = Task { [weak self] in
            try await Task.sleep(nanoseconds: Self.timeout)
            self?.finish(URLError(.timedOut))
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { continuation in
            loaded = continuation
            webView.load(URLRequest(url: url))
        }
        try await Task.sleep(nanoseconds: Self.renderDelay)
        // The completion-handler form: the async one traps when a script
        // evaluates to undefined.
        return try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: result as? String) }
            }
        }
    }

    private func finish(_ error: Error?) {
        guard let loaded else { return }
        self.loaded = nil
        if let error {
            webView.stopLoading()
            loaded.resume(throwing: error)
        } else {
            loaded.resume()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in self.finish(nil) }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finish(error) }
    }

    nonisolated func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
    ) {
        Task { @MainActor in self.finish(error) }
    }
}
