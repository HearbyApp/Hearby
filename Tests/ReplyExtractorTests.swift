import XCTest

@testable import Hearby

/// ⌃⌥L reads the lines that are new in a window since the user sent a
/// message. The failure modes: reading the user's own message back, reading
/// window furniture (input box, status bar), and losing part of the reply.
final class ReplyExtractorTests: XCTestCase {

    private func reply(_ before: String, _ after: String) -> String? {
        ReplyExtractor.reply(before: before, after: after)
    }

    /// Claude Code in Terminal: the message sits in the framed input box when
    /// sent, then moves up into the conversation with the reply under it.
    func testTerminalAgentReplyWithoutInputBoxOrEcho() {
        let before = """
        > earlier question
        ⏺ Earlier answer that was already read.

        ╭──────────────────────────────────────────╮
        │ > can you explain why the build fails on │
        │ the release branch                       │
        ╰──────────────────────────────────────────╯
          ? for shortcuts
        """
        let after = """
        > earlier question
        ⏺ Earlier answer that was already read.

        > can you explain why the build fails on the release branch

        ⏺ The release build signs with a different team.

          That team has no Accessibility grant, so the hotkey is ignored.

        ╭──────────────────────────────────────────╮
        │ >                                        │
        ╰──────────────────────────────────────────╯
          ? for shortcuts
        """
        XCTAssertEqual(
            reply(before, after),
            "⏺ The release build signs with a different team.\n\n  That team has no Accessibility grant, so the hotkey is ignored.")
    }

    /// Seen in Claude Code: the copy missed the end of the previous reply
    /// (the screen was mid-redraw), so it came back as new and was read
    /// before the user's own message. Reading starts after the message.
    func testRedrawnEndOfThePreviousReplyIsNotRead() {
        let before = """
        ⏺ Start it with open /Applications/Hearby.app.

        ────────────────────────────────────────
        ❯ okay it is installed
        ────────────────────────────────────────
          ? for shortcuts
        """
        let after = """
        ⏺ Start it with open /Applications/Hearby.app.

        To go back to the released version, reinstall it from hearby.app.

        Sautéed for 9s · done 1:27 PM

        ❯ okay it is installed

        ⏺ Good. Start with the simplest test.

        ────────────────────────────────────────
        ❯
        ────────────────────────────────────────
          ? for shortcuts
        """
        XCTAssertEqual(reply(before, after), "⏺ Good. Start with the simplest test.")
    }

    func testClaudeCodeTimerLineIsSkipped() {
        let before = "> hi\n"
        let after = """
        > hi
        ⏺ Hello there, friend.
        ✶ Moseying… (12s · ↓ 345 tokens · esc to interrupt)
        (3s · ↑ 1.2k tokens)

        ✻ Worked for 6s · done 1:38 PM
        """
        XCTAssertEqual(reply(before, after), "⏺ Hello there, friend.")
        // A sentence that merely starts the same way is reply.
        XCTAssertEqual(reply(before, "> hi\nWait for 10s and try again.\n"), "Wait for 10s and try again.")
    }

    /// Seen live: a multi-line command and output with blank and
    /// unindented lines were read out.
    func testLongToolOutputIsSkippedUntilClaudeSpeaksAgain() {
        let before = "> fix it\n"
        let after = """
        > fix it
        ⏺ I'm widening the filter now.

        ⏺ Bash(cd /Users/justin/Projects/hearby && python3 - <<'EOF'
              p='Hearby/ReplyReader.swift'; s=open(p).read()
              EOF)
          ⎿      /// Accessibility still reads it:
                 /// "✶ Moseying… (12s · ↓ 345 tokens)",
        private static let progressLine = try! NSRegularExpression(pattern: [

             … +6 lines (ctrl+o to expand)

        ⏺ claude-artifacts - publish_files (MCP)(files: [])
          ⎿  {"slug": "abc"}

        ⏺ Both fixes are in.
        """
        XCTAssertEqual(reply(before, after), "⏺ I'm widening the filter now.\n\n⏺ Both fixes are in.")
    }

    func testToolCallsAndTheirOutputAreSkipped() {
        let before = "> run the tests\n"
        let after = """
        > run the tests
        ⏺ Bash(xcodebuild test -scheme Hearby)
          ⎿  Test Suite 'All tests' passed
             Executed 87 tests, with 0 failures
        ⏺ All 87 tests pass, including the new ones.
        """
        XCTAssertEqual(reply(before, after), "⏺ All 87 tests pass, including the new ones.")
    }

    /// A chat in a browser: the draft is in the box when sent; afterwards the
    /// box is empty and the message and reply are in the conversation.
    func testChatPageReply() {
        let before = """
        New chat
        What is the capital of France?
        Paris.
        Ask anything
        and of Spain?
        """
        let after = """
        New chat
        What is the capital of France?
        Paris.
        and of Spain?
        The capital of Spain is Madrid, its largest city.
        Ask anything
        """
        XCTAssertEqual(reply(before, after), "The capital of Spain is Madrid, its largest city.")
    }

    /// A long session: only what follows the latest message is read, even when
    /// earlier replies said similar things.
    func testOnlyTheLatestReplyInALongSession() {
        let history = (1...300).map { "⏺ Reply number \($0) explained something in detail." }
            .joined(separator: "\n")
        let before = history + "\n> and the last thing?\n"
        let after = history + "\n> and the last thing?\n⏺ The last thing is the snapshot taken when you press Return.\n"
        XCTAssertEqual(reply(before, after), "⏺ The last thing is the snapshot taken when you press Return.")
    }

    /// Paragraphs of the reply can match old blank lines; the reply must
    /// still come back whole, short paragraphs included.
    func testShortParagraphsAreKept() {
        let before = "> go\n\n"
        let after = "> go\n\n⏺ First, a longer opening paragraph here.\n\nDone.\n\nThat is all of it.\n"
        XCTAssertEqual(
            reply(before, after),
            "⏺ First, a longer opening paragraph here.\n\nDone.\n\nThat is all of it.")
    }

    func testStatusBarChangeUnderTheReplyIsSkipped() {
        let before = "> hi\n\n────\n>\n────\n  Context left: 40%"
        let after = "> hi\n⏺ Hello, what should we work on today?\n\n────\n>\n────\n  Context left: 38%"
        XCTAssertEqual(reply(before, after), "⏺ Hello, what should we work on today?")
    }

    func testNothingNewIsNil() {
        let text = "> hi\n⏺ Hello.\n"
        XCTAssertNil(reply(text, text))
        XCTAssertNil(reply(text, text + "\n────\n>\n"))
    }

    /// Code in the reply is left for SpeechTextCleaner, which announces it.
    func testCodeIsKeptForTheCleanerToAnnounce() {
        let before = "> show me\n"
        let after = "> show me\nHere it is:\n```swift\nlet a = 1\n```\nThat sets a.\n"
        let text = reply(before, after)
        XCTAssertEqual(
            SpeechTextCleaner.clean(text ?? ""),
            "Here it is:\nCode block: 1 line of Swift.\nThat sets a.")
    }
}
