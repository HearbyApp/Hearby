import Foundation

/// An article as the reader window shows it: the page's blocks in order
/// (title, headings, paragraphs, list items, code), each made of sentences.
///
/// The sentence is the unit of everything the window does. It is what gets
/// highlighted, what a click starts from and what ←/→ step over. Kokoro
/// gives no word timings, so a finer highlight would only be a guess.
/// Paragraph structure is kept as the page had it, because a wall of sentences
/// is not something anyone wants to read along with.
struct ReaderArticle {
    enum Kind: String {
        case title, heading, paragraph, listItem, code
    }

    struct Block {
        let kind: Kind
        /// Indices into `sentences`.
        let sentences: Range<Int>
    }

    struct Sentence {
        /// What the window shows: the page's own words, or the code itself.
        let text: String
        /// What the voice is given: cleaned for speech, and for code an
        /// announcement ("Code block: 3 lines.") rather than the code.
        let spoken: String
        let block: Int
    }

    let id = UUID()
    let title: String
    /// Where it came from, for the toolbar: "Safari".
    let source: String
    let blocks: [Block]
    let sentences: [Sentence]

    var spokenPieces: [String] { sentences.map(\.spoken) }

    init(title: String, source: String, blocks raw: [(kind: Kind, text: String)]) {
        self.title = title
        self.source = source
        var blocks: [Block] = []
        var sentences: [Sentence] = []
        let titled = title.isEmpty ? raw : [(kind: Kind.title, text: title)] + raw

        for (kind, rawText) in titled {
            let text = kind == .code
                ? rawText.trimmingCharacters(in: .newlines)
                : rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let start = sentences.count
            let blockIndex = blocks.count

            if kind == .code {
                let announced = SpeechTextCleaner.clean("```\n\(text)\n```")
                sentences.append(Sentence(
                    text: text, spoken: announced.isEmpty ? "Code block." : announced, block: blockIndex))
            } else {
                for piece in TextChunker.readablePieces(of: text) {
                    var spoken = SpeechTextCleaner.clean(piece)
                    // Headings carry no full stop on the page; without one the
                    // voice runs straight on into the paragraph under it.
                    if kind == .title || kind == .heading || kind == .listItem {
                        spoken = Self.terminated(spoken)
                    }
                    sentences.append(Sentence(text: piece, spoken: spoken, block: blockIndex))
                }
            }
            if sentences.count > start {
                blocks.append(Block(kind: kind, sentences: start..<sentences.count))
            }
        }
        self.blocks = blocks
        self.sentences = sentences
    }

    /// Blocks from the page script: `k` is "h", "p", "li" or "code".
    init(title: String, source: String, pageBlocks: [(k: String, t: String)]) {
        self.init(title: title, source: source, blocks: pageBlocks.map { block in
            let kind: Kind
            switch block.k {
            case "h": kind = .heading
            case "li": kind = .listItem
            case "code": kind = .code
            default: kind = .paragraph
            }
            return (kind: kind, text: block.t)
        })
    }

    /// Characters still to be spoken from `index` on, for the time left.
    func remainingCharacters(from index: Int) -> Int {
        guard sentences.indices.contains(index) else { return 0 }
        return sentences[index...].reduce(0) { $0 + $1.spoken.count }
    }

    private static func terminated(_ text: String) -> String {
        let s = text.trimmingCharacters(in: .whitespaces)
        guard let last = s.last else { return s }
        return ".!?:;,".contains(last) ? s : s + "."
    }
}
