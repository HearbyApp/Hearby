import XCTest
@testable import Hearby

final class SelectionGrabberTests: XCTestCase {
    func testNoAccessibilitySelectionTriesCopy() {
        XCTAssertTrue(SelectionGrabber.shouldTryCopy(axText: nil, frontmostIsElectron: false))
        XCTAssertTrue(SelectionGrabber.shouldTryCopy(axText: nil, frontmostIsElectron: true))
    }

    func testEmptySelectionInNativeAppSkipsCopy() {
        XCTAssertFalse(SelectionGrabber.shouldTryCopy(axText: "", frontmostIsElectron: false))
    }

    /// VS Code's integrated terminal reports "" from its helper textarea.
    func testEmptySelectionInElectronAppTriesCopy() {
        XCTAssertTrue(SelectionGrabber.shouldTryCopy(axText: "", frontmostIsElectron: true))
    }
}
