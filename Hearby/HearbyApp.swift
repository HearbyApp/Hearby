import SwiftUI
import AppKit

@main
struct HearbyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var speech = SpeechController.shared

    init() {
        // `Hearby.app/Contents/MacOS/Hearby --self-test`
        // loads the installed voice bundle, synthesizes one phrase and exits
        // non-zero if anything is wrong. Run by Scripts/release.sh so a
        // model/config mismatch fails the build instead of shipping mute.
        if CommandLine.arguments.contains("--self-test") { SelfTest.runAndExit() }
    }

    var body: some Scene {
        MenuBarExtra("Hearby", systemImage: speech.menuBarSymbol) {
            MenuBarView()
                .environmentObject(speech)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let serviceProvider = ServiceProvider()
    private let hotKeys = HotKeyManager()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Opened from the disk image or Downloads: offer to install first, so
        // permissions and the welcome window belong to the installed copy.
        if AppMover.offerMoveIfNeeded() { return }

        // Register the object that receives right-click Services invocations.
        NSApp.servicesProvider = serviceProvider
        // Ask the pasteboard server to re-scan Info.plist service definitions
        // so "Speak Selection" shows up without a logout.
        NSUpdateDynamicServices()

        // Global hotkeys: ⌃⌥S speak selection, ⌃⌥R read the browser's page,
        // ⌃⌥L read the last reply in the front window, ⌃⌥X stop. These cover apps the Services menu can't reach (terminal
        // TUIs, VS Code/Electron).
        hotKeys.onSpeak = { [weak self] in self?.speakCurrentSelection() }
        hotKeys.onReadPage = { Task { @MainActor in await PageReader.readFrontPage() } }
        hotKeys.onReadReply = { Task { @MainActor in await ReplyReader.readLastReply() } }
        hotKeys.onStop = { Task { @MainActor in SpeechController.shared.stop() } }
        hotKeys.install()
        // Lets the hotkey fall back to a just-made copy when the frontmost
        // app has no readable selection (mouse-capturing terminal TUIs).
        Task { @MainActor in ClipboardWatcher.shared.start() }
        // "Read This Page" from the menu still means the browser behind it.
        Task { @MainActor in FrontmostApp.shared.start() }
        // Notes where each sent message ends, for ⌃⌥L.
        Task { @MainActor in ReplyWatcher.shared.start() }

        // Warm up the Kokoro sidecar in the background so the first
        // "Speak Selection" doesn't pay the model-load cost.
        Task { await SpeechController.shared.warmUp() }

        // Starts Sparkle's scheduled background checks. Referencing the
        // singleton is what constructs it; it no-ops until a real feed URL
        // is configured.
        _ = Updater.shared

        // A menu-bar-only app that opens nothing looks like a failed launch.
        WelcomeWindow.showIfFirstRun()

        SpeakingHUD.install()
    }

    private func speakCurrentSelection() {
        Task { @MainActor in
            guard Permissions.shared.isTrusted else {
                // The system prompt appears only once per app signature, so on
                // later attempts it does nothing and the user is left with a
                // hotkey that seems broken. Show the window that explains it,
                // but not on top of the system prompt the first time.
                if Permissions.shared.hasPrompted {
                    WelcomeWindow.show()
                } else {
                    Permissions.shared.requestAccess()
                }
                SpeechController.shared.statusMessage =
                    "The keyboard shortcut needs Accessibility access."
                return
            }
            let text = await SelectionGrabber.grabSelectedText()?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let text, !text.isEmpty else {
                SpeechController.shared.statusMessage = "No selected text found."
                return
            }
            await SpeechController.shared.speak(text)
        }
    }

    /// Clicking the Dock icon, which shows only while the reader is open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ReaderWindow.bringToFront()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        SpeechController.shared.shutdown()
    }
}
