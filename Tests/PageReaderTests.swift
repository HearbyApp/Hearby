import XCTest
import WebKit
@testable import Hearby

@MainActor
final class PageReaderTests: XCTestCase {

    // MARK: - AppleScript

    /// The whole of Readability goes through this, so a quote or backslash
    /// that slips past would break every in-tab read.
    func testLiteralSurvivesAppleScriptUnchanged() async {
        let tricky = #"He said "hi" \ then /\d+/.test(x) and "\n" on two"# + "\nlines ¬ é"
        let result = await AppleScript.runInBackground("return \(AppleScript.literal(tricky))")
        XCTAssertEqual(try result.get(), tricky)
    }

    func testRecognisesBrowsersOnly() {
        XCTAssertEqual(Browser.matching(bundleID: "com.apple.Safari")?.isSafari, true)
        XCTAssertEqual(Browser.matching(bundleID: "com.google.Chrome")?.isSafari, false)
        XCTAssertNil(Browser.matching(bundleID: "com.apple.mail"))
        XCTAssertNil(Browser.matching(bundleID: nil))
    }

    func testBrowserScriptsCompile() {
        for browser in Browser.known.filter({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleID) != nil }) {
            XCTAssertNotNil(NSAppleScript(source: browser.frontTabURL), browser.name)
        }
    }

    // MARK: - Extraction

    func testExtractsTheArticleAndDropsThePageAroundIt() async throws {
        let paragraph = "The engine company arrived four minutes after dispatch and stretched a line to the rear. "
        let html = """
        <html><head><title>Fire at Main Street | Daily News</title></head><body>
        <nav><a href="/">Home</a> <a href="/sports">Sports</a> Subscribe now!</nav>
        <aside class="sidebar">Most popular: ten stories you missed</aside>
        <article>
          <h1>Fire at Main Street</h1>
          <p>\(String(repeating: paragraph, count: 4))<sup>[1]</sup></p>
          <figure><img src="x.jpg"><figcaption>Photo by a reader</figcaption></figure>
          <h2>What crews found</h2>
          <table><tr><td>Engine 1</td><td>4 min</td></tr></table>
          <p>\(String(repeating: paragraph, count: 3))</p>
          <pre><code>line one
        line two</code></pre>
          <p>See also</p>
          <ul><li><a href="/a">Fire safety</a></li><li><a href="/b">Engine company</a></li></ul>
        </article>
        <footer>Copyright Daily News. Privacy policy.</footer>
        </body></html>
        """
        let extracted = try await extract(html)
        let text = try XCTUnwrap(extracted["text"] as? String)

        XCTAssertTrue(text.contains("The engine company arrived"))
        XCTAssertTrue(text.contains("\n\nWhat crews found\n\n"), "headings are their own paragraph")
        XCTAssertTrue(text.contains("```\nline one\nline two\n```"), "code is fenced for the cleaner")
        XCTAssertTrue(text.contains("Engine 1, 4 min"))
        XCTAssertTrue(text.hasSuffix("```"), "the trailing link list is dropped, the code before it kept")
        for junk in ["Subscribe now", "Most popular", "Photo by a reader", "[1]", "Privacy policy", "Fire safety"] {
            XCTAssertFalse(text.contains(junk), junk)
        }
        // The headline is read once, from the title, not again as the first heading.
        XCTAssertFalse(text.hasPrefix("Fire at Main Street"))

        // The same article as blocks, for the reader window.
        let blocks = try XCTUnwrap(extracted["blocks"] as? [[String: String]])
        XCTAssertEqual(blocks.first?["k"], "p")
        XCTAssertTrue(blocks.contains { $0["k"] == "h" && $0["t"] == "What crews found" })
        XCTAssertTrue(blocks.contains { $0["k"] == "code" && $0["t"] == "line one\nline two" })
        XCTAssertEqual(blocks.last?["k"], "code")
    }

    func testReportsHomePagesAsHavingNoArticle() async throws {
        let teaser = "<div><h3>Council approves new station</h3><p>By Pat Lee</p><p>2 hours ago</p></div>"
        let extracted = try await extract(
            "<html><body><main>\(String(repeating: teaser, count: 30))</main></body></html>")
        XCTAssertEqual(extracted["error"] as? String, "no-article")
    }

    /// Newsletters often give every short sentence its own paragraph; that's
    /// still an article, not a home page.
    func testReadsNewslettersWithOneSentenceParagraphs() async throws {
        let sentences = (1...40).map { "<p>Claude changed in a big way this week, part \($0).</p>" }.joined()
        let extracted = try await extract(
            "<html><head><title>This week in AI</title></head><body><article>\(sentences)</article></body></html>")
        XCTAssertNil(extracted["error"])
        XCTAssertTrue((extracted["text"] as? String)?.contains("part 40.") == true)
    }

    /// Next.js sends the article as a hidden React segment that a script moves
    /// into place on the next animation frame, which an off-screen view or a
    /// background tab never gets. superpowerdaily.com read as its tagline.
    func testReadsArticlesReactStreamedButNotYetRevealed() async throws {
        let paragraphs = (1...12).map {
            "<p>Google began rolling out the update to eligible subscribers on day \($0), and users can change the world as they explore it.</p>"
        }.joined()
        let html = """
        <html><head><title>Google adds live editing</title></head><body>
        <header><p>Superpower Daily</p><p>The daily AI market read for people tracking models and tools.</p></header>
        <main><!--$?--><template id="B:4"></template><p>Loading page…</p><!--/$--></main>
        <div hidden id="S:4"><article><h2>Lead story</h2>\(paragraphs)</article></div>
        </body></html>
        """
        let extracted = try await extract(html)
        XCTAssertNil(extracted["error"])
        let text = try XCTUnwrap(extracted["text"] as? String)
        XCTAssertTrue(text.contains("on day 12,"), text)
        XCTAssertFalse(text.contains("daily AI market read"), text)
    }

    func testReportsPagesWithoutAnArticle() async throws {
        let extracted = try await extract("<html><body><button>Log in</button></body></html>")
        XCTAssertNotNil(extracted["error"])
    }

    /// Runs the shipped script the way the off-screen fallback does.
    private func extract(_ html: String) async throws -> [String: Any] {
        let script = try XCTUnwrap(PageReader.extractionScript, "Readability.js missing from the bundle")
        let webView = WKWebView()
        let loaded = LoadWaiter()
        webView.navigationDelegate = loaded
        webView.loadHTMLString(html, baseURL: URL(string: "https://news.example.com/fire"))
        await loaded.wait()
        let json = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            webView.evaluateJavaScript(script) { result, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: result as? String ?? "") }
            }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }
}

private final class LoadWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var done = false

    @MainActor
    func wait() async {
        if done { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        done = true
        continuation?.resume()
        continuation = nil
    }
}
