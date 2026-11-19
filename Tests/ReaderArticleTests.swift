import XCTest
@testable import Hearby

final class ReaderArticleTests: XCTestCase {

    private func article() -> ReaderArticle {
        ReaderArticle(title: "Build a Weather Station", source: "Safari", pageBlocks: [
            (k: "p", t: "A weather station is a friendly first project. You need a sensor and an afternoon."),
            (k: "h", t: "Wiring the sensor"),
            (k: "p", t: "Connect four wires. Check each pin."),
            (k: "li", t: "Power and ground"),
            (k: "code", t: "sudo apt update\nsudo apt install python3-pip\npip3 install bme280"),
        ])
    }

    /// Paragraph structure is the point of the reader: each page block stays
    /// its own block, in order, with its own sentences.
    func testKeepsTheBlocksOfThePage() {
        let a = article()
        XCTAssertEqual(a.blocks.map(\.kind), [.title, .paragraph, .heading, .paragraph, .listItem, .code])
        XCTAssertEqual(a.blocks.map(\.sentences.count), [1, 2, 1, 2, 1, 1])
        XCTAssertEqual(a.sentences[1].text, "A weather station is a friendly first project.")
        XCTAssertEqual(a.sentences[2].text, "You need a sensor and an afternoon.")
        // Every sentence points back at its block, and the blocks cover the
        // sentences exactly once.
        for (index, block) in a.blocks.enumerated() {
            for sentence in block.sentences { XCTAssertEqual(a.sentences[sentence].block, index) }
        }
        XCTAssertEqual(a.blocks.last?.sentences.upperBound, a.sentences.count)
    }

    func testCodeIsShownButAnnounced() {
        let code = article().sentences.last!
        XCTAssertTrue(code.text.hasPrefix("sudo apt update"))
        XCTAssertEqual(code.spoken, "Code block: 3 lines.")
    }

    /// Without a full stop the voice runs a heading into the paragraph.
    func testHeadingsGetAPause() {
        let a = article()
        XCTAssertEqual(a.sentences[0].spoken, "Build a Weather Station.")
        XCTAssertEqual(a.sentences[3].spoken, "Wiring the sensor.")
        XCTAssertEqual(a.sentences[3].text, "Wiring the sensor", "the page text is shown as it was")
    }

    func testLongSentencesAreSplitIntoClickablePieces() {
        let long = String(repeating: "the crew stretched a line to the rear and checked the stairs, ", count: 12)
        let a = ReaderArticle(title: "", source: "Safari", pageBlocks: [(k: "p", t: long)])
        XCTAssertGreaterThan(a.sentences.count, 1)
        XCTAssertTrue(a.sentences.allSatisfy { $0.text.count <= 300 })
    }

    func testEmptyBlocksAreDropped() {
        let a = ReaderArticle(title: "", source: "Safari", pageBlocks: [(k: "p", t: "  "), (k: "p", t: "Hello there.")])
        XCTAssertEqual(a.blocks.count, 1)
        XCTAssertEqual(a.sentences.map(\.text), ["Hello there."])
    }

    // MARK: - Grouping whole sentences into chunks

    func testGroupsCoverEveryPieceOnceAndInOrder() {
        let lengths = [40, 50, 30, 120, 90, 500, 20, 20]
        let groups = TextChunker.groups(lengths: lengths)
        XCTAssertEqual(groups.flatMap { Array($0) }, Array(lengths.indices))
        // The first chunk stays short so speech starts quickly.
        XCTAssertLessThanOrEqual(lengths[groups[0]].reduce(0, +) + groups[0].count - 1, 100)
        // A piece over the limit is never cut; it gets a chunk of its own.
        XCTAssertTrue(groups.contains(5..<6))
    }

    func testGroupsOfNothing() {
        XCTAssertTrue(TextChunker.groups(lengths: []).isEmpty)
    }
}
