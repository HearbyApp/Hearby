import AppKit
import Combine
import SwiftUI

/// The reader window "Read This Page" (⌃⌥R) opens: the whole article, with
/// the sentence being spoken highlighted and kept in view, the way Speechify
/// shows it. Someone who asks for a whole page wants to read along, and the
/// speaking pill at the top of the screen only has room for a sentence.
///
/// It stays open when the reading ends, so any sentence can be clicked to
/// hear it again; Close (or Esc) stops the voice and closes it.
@MainActor
enum ReaderWindow {
    private static var controller: NSWindowController?
    private static let delegate = Delegate()
    private static var keyMonitor: Any?
    private(set) static var isVisible = false

    static func show(_ article: ReaderArticle) {
        ReaderModel.shared.load(article)
        let window = controller?.window ?? makeWindow()
        window.title = article.title.isEmpty ? "Hearby Reader" : article.title
        present(window)
    }

    /// The Dock icon, while the window is open, brings it back.
    static func bringToFront() {
        guard isVisible, let window = controller?.window else { return }
        present(window)
    }

    static func close() {
        controller?.window?.performClose(nil)
    }

    private static func present(_ window: NSWindow) {
        // A menu-bar app has no Dock icon or ⌘-Tab entry, so a big window
        // that falls behind the browser would be hard to find again. Be a
        // regular app while it is open.
        NSApp.setActivationPolicy(.regular)
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        isVisible = true
        installKeys()
        SpeakingHUD.update()
    }

    private static func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: defaultFrame(),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.minSize = NSSize(width: 560, height: 420)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.tabbingMode = .disallowed
        window.delegate = delegate
        window.contentView = NSHostingView(rootView: ReaderView())
        window.setFrame(defaultFrame(), display: false)
        // After the default, so a size the user chose wins from then on.
        window.setFrameAutosaveName("HearbyReader")
        controller = NSWindowController(window: window)
        return window
    }

    /// Most of the screen the pointer is on: reading a whole page is the
    /// one thing the user is doing.
    private static func defaultFrame() -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let width = min(visible.width * 0.75, 1280)
        let height = visible.height * 0.86
        return NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height)
    }

    /// Space pauses, ←/→ step a sentence, Esc closes. A local monitor rather
    /// than SwiftUI shortcuts: unmodified keys never reach those reliably.
    private static func installKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let window = controller?.window, event.window === window,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty
            else { return event }
            let model = ReaderModel.shared
            switch Int(event.keyCode) {
            case 49: model.togglePlay()          // space
            case 123: model.step(-1)             // ←
            case 124: model.step(1)              // →
            case 53: close()                     // esc
            default: return event
            }
            return nil
        }
    }

    fileprivate static func didClose() {
        isVisible = false
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        ReaderModel.shared.stop()
        NSApp.setActivationPolicy(.accessory)
        SpeakingHUD.update()
    }

    private final class Delegate: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated { ReaderWindow.didClose() }
        }
    }
}

/// The reader's state: which article, which sentence. Playback itself is
/// SpeechController's; this only steers it.
@MainActor
final class ReaderModel: ObservableObject {
    static let shared = ReaderModel()

    @Published private(set) var article: ReaderArticle?
    /// The sentence being read, or where reading stopped.
    @Published private(set) var position = 0
    /// Bumped to make the text scroll to `position` even when the user has
    /// scrolled away from it: a click, a step, "Back to current".
    @Published private(set) var followRequest = 0

    private let speech = SpeechController.shared
    private var subscriptions: Set<AnyCancellable> = []

    private init() {
        speech.$captionIndex
            .sink { [weak self] index in
                guard let self, self.speech.source == .reader, self.position != index else { return }
                self.position = index
            }
            .store(in: &subscriptions)
    }

    /// Playing or paused, as opposed to stopped or finished.
    var isActive: Bool { speech.source == .reader && speech.phase != .idle }
    var isPlaying: Bool { isActive && !speech.isPaused }

    func load(_ article: ReaderArticle) {
        if isActive { speech.stop() }
        self.article = article
        position = 0
        followRequest += 1
    }

    func play(from index: Int) {
        guard let article, article.sentences.indices.contains(index) else { return }
        position = index
        followRequest += 1
        Task { await speech.speakReader(article.spokenPieces, from: index) }
    }

    func togglePlay() {
        if isActive {
            speech.togglePause()
            return
        }
        guard let article else { return }
        // Finished: start over. Stopped partway: carry on from there.
        play(from: position >= article.sentences.count - 1 ? 0 : position)
    }

    func step(_ delta: Int) {
        guard let article else { return }
        play(from: min(max(position + delta, 0), article.sentences.count - 1))
    }

    /// Speed and voice apply from the next synthesis, and the chunks ahead
    /// are already made, so restart from the current sentence to hear the
    /// change at once.
    func settingsChanged() {
        if isActive { play(from: position) }
    }

    func scrollToCurrent() { followRequest += 1 }

    func stop() {
        if speech.source == .reader { speech.stop() }
    }
}

// MARK: - The window's content

private struct ReaderView: View {
    @ObservedObject private var model = ReaderModel.shared
    @ObservedObject private var speech = SpeechController.shared
    @AppStorage("readerFontSize") private var fontSize = 20.0
    @AppStorage("readerShowsOverview") private var showOverview = true
    @State private var currentIsVisible = true

    private static let speeds: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let article = model.article {
                ReaderDocument(
                    article: article,
                    position: model.position,
                    followRequest: model.followRequest,
                    fontSize: fontSize,
                    showOverview: showOverview,
                    onSeek: { model.play(from: $0) },
                    onCurrentVisibility: { visible in
                        if currentIsVisible != visible { currentIsVisible = visible }
                    })
            } else {
                Spacer()
            }
            Divider()
            footer
        }
        .frame(minWidth: 560, minHeight: 420)
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            Text("From \(model.article?.source ?? "the web")")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                iconButton("backward.end.fill", help: "Previous sentence (←)") { model.step(-1) }
                Button { model.togglePlay() } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
                .help(model.isPlaying ? "Pause (space)" : "Play (space)")
                .accessibilityLabel(model.isPlaying ? "Pause" : "Play")
                iconButton("forward.end.fill", help: "Next sentence (→)") { model.step(1) }
            }

            HStack(spacing: 6) {
                Menu {
                    ForEach(Self.speeds, id: \.self) { value in
                        Button(Self.speedLabel(value)) {
                            speech.speed = value
                            model.settingsChanged()
                        }
                    }
                } label: {
                    Text(Self.speedLabel(speech.speed)).monospacedDigit()
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Speed")

                if speech.kokoroReady && !speech.voices.isEmpty {
                    Menu {
                        ForEach(NativeKokoroEngine.voicesByLanguage, id: \.language) { group in
                            Section(group.language) {
                                ForEach(group.voices, id: \.name) { voice in
                                    Button(voice.displayName) {
                                        speech.voice = voice.name
                                        model.settingsChanged()
                                    }
                                }
                            }
                        }
                    } label: {
                        Text(Self.voiceName(speech.voice))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Voice")
                }

                Menu {
                    Button("Larger Text") { fontSize = min(fontSize + 2, 34) }
                    Button("Smaller Text") { fontSize = max(fontSize - 2, 14) }
                    Button("Default Size") { fontSize = 20 }
                } label: {
                    Image(systemName: "textformat.size")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Text size")

                Toggle(isOn: $showOverview) {
                    Image(systemName: "sidebar.right")
                }
                .toggleStyle(.button)
                .help(showOverview ? "Hide the overview" : "Show where you are in the article")

                Button { ReaderWindow.close() } label: {
                    Label("Close", systemImage: "xmark")
                }
                .help("Stop reading and close (Esc)")
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(height: 56)
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private static func speedLabel(_ value: Double) -> String {
        String(format: value == value.rounded() ? "%.1f×" : "%.2g×", value)
    }

    private static func voiceName(_ name: String) -> String {
        NativeKokoroEngine.voicesByLanguage
            .flatMap(\.voices)
            .first { $0.name == name }?.displayName ?? "Voice"
    }

    // MARK: Footer

    private var footer: some View {
        let total = model.article?.sentences.count ?? 0
        let position = min(model.position, max(total - 1, 0))
        return HStack(spacing: 14) {
            Text(total > 0 ? "Sentence \(position + 1) of \(total)" : "")
                .monospacedDigit()
                .frame(minWidth: 140, alignment: .leading)
            ProgressView(value: total > 0 ? Double(position + 1) / Double(total) : 0)
                .progressViewStyle(.linear)
            if !currentIsVisible {
                Button("Back to Current") { model.scrollToCurrent() }
                    .controlSize(.small)
            }
            Text(timeLeft(from: position))
                .monospacedDigit()
                .frame(minWidth: 120, alignment: .trailing)
            Text("Click any sentence to start there")
                .foregroundStyle(.tertiary)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .frame(height: 36)
    }

    /// About 15 characters a second at 1×, the pace Kokoro speaks at.
    private func timeLeft(from position: Int) -> String {
        guard let article = model.article else { return "" }
        let seconds = Double(article.remainingCharacters(from: position)) / (15 * max(speech.speed, 0.5))
        if seconds < 60 { return "Under a minute left" }
        return "About \(Int((seconds / 60).rounded())) min left"
    }
}

// MARK: - The article text and the overview

/// AppKit's text system rather than SwiftUI Text: it can say which
/// character was clicked, where a sentence sits on screen, and highlight a
/// range without laying the article out again.
private struct ReaderDocument: NSViewRepresentable {
    let article: ReaderArticle
    let position: Int
    let followRequest: Int
    let fontSize: Double
    let showOverview: Bool
    let onSeek: (Int) -> Void
    let onCurrentVisibility: (Bool) -> Void

    func makeNSView(context: Context) -> ReaderDocumentView { ReaderDocumentView() }

    func updateNSView(_ view: ReaderDocumentView, context: Context) {
        view.onSeek = onSeek
        view.onCurrentVisibility = onCurrentVisibility
        view.update(
            article: article, fontSize: CGFloat(fontSize), showOverview: showOverview,
            position: position, followRequest: followRequest)
    }
}

private extension NSAttributedString.Key {
    /// The block kind under each character, for the overview's shading.
    static let readerKind = NSAttributedString.Key("HearbyReaderKind")
}

final class ReaderDocumentView: NSView {
    var onSeek: ((Int) -> Void)?
    var onCurrentVisibility: ((Bool) -> Void)?

    let scrollView = NSScrollView()
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
    let textView: SentenceTextView
    private let overview = OverviewView()

    private var articleID: UUID?
    private var fontSize: CGFloat = 0
    private var showOverview = true
    private var lastFollowRequest = -1
    private(set) var sentenceRanges: [NSRange] = []
    private(set) var highlighted: Int?

    private static let overviewWidth: CGFloat = 120

    override init(frame: NSRect) {
        storage.addLayoutManager(layoutManager)
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        textView = SentenceTextView(frame: .zero, textContainer: container)
        super.init(frame: frame)

        textView.isEditable = false
        textView.isSelectable = false
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.onClick = { [weak self] character in self?.clicked(character) }

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.contentView.postsBoundsChangedNotifications = true
        addSubview(scrollView)

        overview.document = self
        addSubview(overview)

        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView)
        textView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled), name: NSView.frameDidChangeNotification, object: textView)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func update(article: ReaderArticle, fontSize: CGFloat, showOverview: Bool, position: Int, followRequest: Int) {
        let newArticle = article.id != articleID
        if newArticle || fontSize != self.fontSize {
            articleID = article.id
            self.fontSize = fontSize
            rebuild(article)
            needsLayout = true
            layoutSubtreeIfNeeded()
            if newArticle { scrollView.contentView.scroll(to: .zero) }
            highlighted = nil
        }
        if showOverview != self.showOverview {
            self.showOverview = showOverview
            needsLayout = true
        }
        let forced = followRequest != lastFollowRequest
        lastFollowRequest = followRequest
        setHighlight(position, forceScroll: forced)
    }

    override func layout() {
        super.layout()
        let overviewWidth = showOverview ? Self.overviewWidth : 0
        scrollView.frame = NSRect(x: 0, y: 0, width: bounds.width - overviewWidth, height: bounds.height)
        overview.frame = NSRect(x: bounds.width - overviewWidth, y: 0, width: overviewWidth, height: bounds.height)
        overview.isHidden = !showOverview
        // A reading column about 70 characters wide, centered, however wide
        // the window is.
        let column = fontSize * 34
        let side = max(28, (scrollView.contentSize.width - column) / 2).rounded()
        if textView.textContainerInset.width != side {
            textView.textContainerInset = NSSize(width: side, height: 44)
        }
        overview.needsDisplay = true
    }

    // MARK: Building the text

    private func rebuild(_ article: ReaderArticle) {
        let serifDescriptor = NSFont.systemFont(ofSize: fontSize).fontDescriptor.withDesign(.serif)
        func serif(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
            let base = NSFont.systemFont(ofSize: size, weight: weight)
            guard let descriptor = base.fontDescriptor.withDesign(.serif) ?? serifDescriptor else { return base }
            return NSFont(descriptor: descriptor, size: size) ?? base
        }

        let text = NSMutableAttributedString()
        var ranges: [NSRange] = []
        for block in article.blocks {
            let style = NSMutableParagraphStyle()
            var attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.labelColor, .readerKind: block.kind.rawValue,
            ]
            switch block.kind {
            case .title:
                attributes[.font] = serif(fontSize * 1.75, .bold)
                style.lineHeightMultiple = 1.1
                style.paragraphSpacing = fontSize * 1.1
            case .heading:
                attributes[.font] = serif(fontSize * 1.3, .semibold)
                style.lineHeightMultiple = 1.15
                style.paragraphSpacingBefore = fontSize * 0.9
                style.paragraphSpacing = fontSize * 0.45
            case .paragraph:
                attributes[.font] = serif(fontSize, .regular)
                style.lineHeightMultiple = 1.3
                style.paragraphSpacing = fontSize * 0.85
            case .listItem:
                attributes[.font] = serif(fontSize, .regular)
                style.lineHeightMultiple = 1.3
                style.paragraphSpacing = fontSize * 0.4
                style.headIndent = fontSize * 1.3
                style.tabStops = [NSTextTab(textAlignment: .left, location: fontSize * 1.3)]
            case .code:
                attributes[.font] = NSFont.monospacedSystemFont(ofSize: fontSize * 0.78, weight: .regular)
                attributes[.foregroundColor] = NSColor.secondaryLabelColor
                style.lineHeightMultiple = 1.15
                style.firstLineHeadIndent = fontSize
                style.headIndent = fontSize
                style.paragraphSpacing = 0
            }
            attributes[.paragraphStyle] = style

            if block.kind == .listItem {
                text.append(NSAttributedString(string: "•\t", attributes: attributes))
            }
            for index in block.sentences {
                if index > block.sentences.lowerBound {
                    text.append(NSAttributedString(string: " ", attributes: attributes))
                }
                let sentence = article.sentences[index].text
                ranges.append(NSRange(location: text.length, length: (sentence as NSString).length))
                text.append(NSAttributedString(string: sentence, attributes: attributes))
            }
            if block.kind == .code {
                // Space below the code, as a paragraph would have.
                let after = style.mutableCopy() as! NSMutableParagraphStyle
                after.paragraphSpacing = fontSize * 0.85
                text.addAttribute(.paragraphStyle, value: after,
                                  range: NSRange(location: text.length - 1, length: 1))
            }
            text.append(NSAttributedString(string: "\n", attributes: attributes))
        }
        storage.setAttributedString(text)
        sentenceRanges = ranges
    }

    // MARK: Highlight and follow

    private func setHighlight(_ index: Int, forceScroll: Bool) {
        guard sentenceRanges.indices.contains(index) else { return }
        let changed = index != highlighted
        // Follow along only while the user can see where the voice was: if
        // they scrolled away to look at something, leave them there.
        let wasFollowing = highlighted.map(isSentenceVisible) ?? true
        if changed {
            let all = NSRange(location: 0, length: storage.length)
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
            layoutManager.addTemporaryAttribute(
                .backgroundColor, value: NSColor.controlAccentColor.withAlphaComponent(0.24),
                forCharacterRange: sentenceRanges[index])
            highlighted = index
            overview.needsDisplay = true
        }
        if forceScroll || (changed && wasFollowing) {
            scroll(toSentence: index)
        } else {
            reportVisibility()
        }
    }

    func rect(ofSentence index: Int) -> NSRect {
        let glyphs = layoutManager.glyphRange(forCharacterRange: sentenceRanges[index], actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
        rect.origin.x += textView.textContainerOrigin.x
        rect.origin.y += textView.textContainerOrigin.y
        return rect
    }

    private func isSentenceVisible(_ index: Int) -> Bool {
        guard sentenceRanges.indices.contains(index) else { return true }
        return scrollView.contentView.bounds.intersects(rect(ofSentence: index))
    }

    /// Puts the sentence a third of the way down, where the eye rests,
    /// with the lines after it in view.
    private func scroll(toSentence index: Int) {
        let target = rect(ofSentence: index)
        scrollTo(y: target.minY - scrollView.contentView.bounds.height * 0.33, animated: true)
    }

    func scrollTo(y: CGFloat, animated: Bool) {
        let clip = scrollView.contentView
        let maxY = max(0, textView.frame.height - clip.bounds.height)
        let point = NSPoint(x: 0, y: min(max(0, y), maxY))
        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.35
                context.allowsImplicitAnimation = true
                clip.animator().setBoundsOrigin(point)
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scrollView.reflectScrolledClipView(clip)
                    self.reportVisibility()
                }
            })
        } else {
            clip.setBoundsOrigin(point)
            scrollView.reflectScrolledClipView(clip)
        }
    }

    @objc private func scrolled() {
        overview.needsDisplay = true
        reportVisibility()
    }

    private func reportVisibility() {
        guard let highlighted else { return }
        onCurrentVisibility?(isSentenceVisible(highlighted))
    }

    // MARK: Clicks

    func sentence(atCharacter character: Int) -> Int? {
        if let exact = sentenceRanges.firstIndex(where: { NSLocationInRange(character, $0) }) { return exact }
        // Between two sentences: the one just before.
        return sentenceRanges.lastIndex { $0.location <= character }
    }

    private func clicked(_ character: Int) {
        if let index = sentence(atCharacter: character) { onSeek?(index) }
    }

    /// The overview's coordinates are the document's, scaled.
    func character(atDocumentY y: CGFloat) -> Int? {
        guard storage.length > 0 else { return nil }
        let point = NSPoint(x: 1, y: max(0, y - textView.textContainerOrigin.y))
        let glyph = layoutManager.glyphIndex(for: point, in: container)
        return layoutManager.characterIndexForGlyph(at: glyph)
    }

    var textStorage: NSTextStorage { storage }
    var textLayoutManager: NSLayoutManager { layoutManager }
    var textContainer: NSTextContainer { container }
}

/// Clicking a sentence starts reading there. Not selectable: a click is a
/// seek, and the arrow keys and space belong to the player.
final class SentenceTextView: NSTextView {
    var onClick: ((Int) -> Void)?

    override var acceptsFirstResponder: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let layoutManager, let textContainer else { return }
        let point = convert(event.locationInWindow, from: nil)
        let inContainer = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        var fraction: CGFloat = 0
        let glyph = layoutManager.glyphIndex(for: inContainer, in: textContainer, fractionOfDistanceThroughGlyph: &fraction)
        let line = layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        // Only on the text itself, not the margin beside or below it.
        guard line.insetBy(dx: -6, dy: -2).contains(inContainer) else { return }
        onClick?(layoutManager.characterIndexForGlyph(at: glyph))
    }

    override func mouseMoved(with event: NSEvent) { NSCursor.pointingHand.set() }
    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
}

/// The whole article in miniature down the right side, the way a code
/// editor's minimap shows a file: one bar per line of text, headings darker,
/// the sentence being read in the accent color, and a box around the part
/// on screen. Drag to scroll; click to start reading there.
final class OverviewView: NSView {
    weak var document: ReaderDocumentView?
    private var dragged = false

    private let padding: CGFloat = 14

    override var isFlipped: Bool { true }

    /// Document points to overview points. The whole article always fits,
    /// and a short one isn't blown up past a readable miniature.
    private func scale(_ document: ReaderDocumentView) -> CGFloat {
        let height = max(document.textView.frame.height, 1)
        return min(0.16, (bounds.height - padding * 2) / height)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.underPageBackgroundColor.withAlphaComponent(0.35).setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill()

        guard let document else { return }
        let layoutManager = document.textLayoutManager
        let container = document.textContainer
        let storage = document.textStorage
        guard storage.length > 0 else { return }

        let scale = scale(document)
        let inset = document.textView.textContainerOrigin
        let xScale = (bounds.width - padding * 2) / max(container.size.width, 1)
        let current = document.highlighted.flatMap {
            document.sentenceRanges.indices.contains($0) ? document.sentenceRanges[$0] : nil
        }

        let glyphs = layoutManager.glyphRange(for: container)
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, glyphRange, _ in
            guard used.width > 2 else { return }
            let characters = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            let kind = storage.attribute(.readerKind, at: characters.location, effectiveRange: nil) as? String
            let color: NSColor
            if let current, NSIntersectionRange(current, characters).length > 0 {
                color = .controlAccentColor
            } else if kind == ReaderArticle.Kind.title.rawValue || kind == ReaderArticle.Kind.heading.rawValue {
                color = NSColor.labelColor.withAlphaComponent(0.55)
            } else if kind == ReaderArticle.Kind.code.rawValue {
                color = NSColor.labelColor.withAlphaComponent(0.14)
            } else {
                color = NSColor.labelColor.withAlphaComponent(0.24)
            }
            color.setFill()
            let bar = NSRect(
                x: self.padding + used.minX * xScale,
                y: self.padding + (used.minY + inset.y) * scale,
                width: max(2, used.width * xScale),
                height: max(1, used.height * scale * 0.55))
            NSBezierPath(roundedRect: bar, xRadius: 0.75, yRadius: 0.75).fill()
        }

        let visible = document.scrollView.contentView.bounds
        let box = NSRect(
            x: padding - 6, y: padding + visible.minY * scale,
            width: bounds.width - padding * 2 + 12, height: max(12, visible.height * scale))
        let path = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4)
        NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
        path.fill()
        NSColor.controlAccentColor.withAlphaComponent(0.45).setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    private func documentY(_ event: NSEvent) -> CGFloat? {
        guard let document else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        return (point.y - padding) / scale(document)
    }

    override func mouseDown(with event: NSEvent) { dragged = false }

    override func mouseDragged(with event: NSEvent) {
        guard let document, let y = documentY(event) else { return }
        dragged = true
        document.scrollTo(y: y - document.scrollView.contentView.bounds.height / 2, animated: false)
    }

    override func mouseUp(with event: NSEvent) {
        guard !dragged, let document, let y = documentY(event),
              let character = document.character(atDocumentY: y),
              let index = document.sentence(atCharacter: character)
        else { return }
        document.onSeek?(index)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
