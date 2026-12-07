import XCTest

@testable import Hearby

/// Kokoro says "read" as "reed" every time. Past-tense uses are respelled
/// "red"; anything unclear keeps "reed".
final class HomographsTests: XCTestCase {

    private func spoken(_ text: String) -> String { Homographs.respell(text) }

    func testPastTenseBecomesRed() {
        let past = [
            "It was read aloud.": "It was red aloud.",
            "I've already read it.": "I've already red it.",
            "Has the file been read?": "Has the file been red?",
            "Anything extra gets read.": "Anything extra gets red.",
            "It read the status line too.": "It red the status line too.",
            "Hearby read the status.": "Hearby red the status.",
            "The app read the whole page.": "The app red the whole page.",
            "And the app read every sentence I sent.": "And the app red every sentence I sent.",
            "She had read every page.": "She had red every page.",
            "It's read twice.": "It's red twice.",
            "I read it yesterday.": "I red it yesterday.",
        ]
        for (input, expected) in past { XCTAssertEqual(spoken(input), expected, input) }
    }

    func testPresentAndImperativeStayReed() {
        let unchanged = [
            "Read This Page reads the article.",
            "Please read the reply.",
            "It did read the status.",
            "Can it read the terminal?",
            "This makes it read better.",
            "I want to read it.",
            "I read the news every morning.",
            "That was a good read.",
            "They will read it later.",
            "The file has read-only access and the reader is ready.",
            "Let's read the reply.",
            "Hearby's reader window.",
            "Press Read Last Reply.",
        ]
        for text in unchanged { XCTAssertEqual(spoken(text), text, text) }
    }

    func testCaseIsKept() {
        XCTAssertEqual(spoken("It was READ."), "It was RED.")
        XCTAssertEqual(spoken("Was it Read?"), "Was it Red?")
    }
}
