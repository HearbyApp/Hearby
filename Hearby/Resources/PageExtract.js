// Turns the page it runs in into text for "Read This Page".
//
// Not a standalone script: PageReader.swift wraps Readability.js and this file
// in one function, so this is that function's body and its `return` hands a
// JSON string back to AppleScript or WKWebView: { title, text } on success,
// { error } when the page has no article.
//
// Readability is the engine behind Firefox's Reader View, the same one the
// Distill extension uses. It returns the article as DOM rather than HTML
// (the `serializer` option) because pages with a Trusted Types policy, Google's
// among them, throw on any innerHTML assignment.

var article;
try {
  article = new Readability(document.cloneNode(true), {
    charThreshold: 300,
    // Kept so reference lists can be recognised below; nothing is styled.
    keepClasses: true,
    serializer: function (el) { return el; }
  }).parse();
} catch (e) {
  return JSON.stringify({ error: "readability", detail: String(e) });
}
if (!article || !article.content) return JSON.stringify({ error: "no-article" });

// Each block becomes its own paragraph, so the voice pauses between them the
// way a reader's eye does. Code is fenced so SpeechTextCleaner announces it
// ("Code block: 12 lines of Python") instead of reading it out.
var BLOCK = /^(P|DIV|SECTION|ARTICLE|MAIN|HEADER|FOOTER|BLOCKQUOTE|H[1-6]|LI|UL|OL|DL|DT|DD|TABLE|THEAD|TBODY|TR|HR)$/;
// Captions and footnote markers ("[12]") interrupt the sentence they sit in.
var SKIP = /^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE|FIGCAPTION|IMG|PICTURE|SVG|VIDEO|AUDIO|IFRAME|SUP|BUTTON|FORM|ASIDE)$/;
// Where an encyclopedia or long-read stops being the article: a heading
// like this starts lists of sources nobody wants read aloud. Readability
// often drops those headings (Wikipedia's among them) but keeps the list, so
// the lists are also recognised by class.
var BACK_MATTER = /^(references|notes|footnotes|citations|sources|bibliography|see also|external links|further reading)$/i;
var BACK_MATTER_CLASS = /(^|\s)(references|reflist|refbegin|footnotes?|citations?|navbox|catlinks|mw-editsection|infobox|hatnote|noprint)(\s|$)/i;
var blocks = [];
var line = "";
var done = false;

function flush() {
  // Table cells end in ", " so a row reads as a list; drop the last one.
  var text = line.replace(/\s+/g, " ").replace(/[\s,]+$/, "").trim();
  if (text) blocks.push(text);
  line = "";
}

function walk(node) {
  for (var child = node.firstChild; child && !done; child = child.nextSibling) {
    if (child.nodeType === 3) { line += child.nodeValue; continue; }
    if (child.nodeType !== 1) continue;
    var tag = child.tagName.toUpperCase();
    if (SKIP.test(tag) || BACK_MATTER_CLASS.test(child.getAttribute("class") || "")) continue;
    if (/^H[1-6]$/.test(tag) && BACK_MATTER.test(child.textContent.replace(/\s+/g, " ").trim())) {
      flush();
      done = true;
      return;
    }
    if (tag === "BR") { flush(); continue; }
    if (tag === "PRE") {
      flush();
      blocks.push("```\n" + child.textContent.replace(/\n+$/, "") + "\n```");
      continue;
    }
    if (tag === "TD" || tag === "TH") { walk(child); line += ", "; continue; }
    if (BLOCK.test(tag)) { flush(); walk(child); flush(); continue; }
    walk(child);
  }
}

walk(article.content);
flush();

// "See also" links, share prompts and author names trail many articles once
// their heading is gone. Real paragraphs are longer than this.
function isTrailingJunk(b) { return b.indexOf("```") !== 0 && b.split(" ").length < 8; }
while (blocks.length && isTrailingJunk(blocks[blocks.length - 1])) blocks.pop();

// A home page or section front simplifies to headlines, bylines and labels.
// Reading those is noise, so when most of the text isn't sentences, report
// that there's no article. A sentence is anything that ends like one or is
// long: newsletters often give each short sentence its own paragraph.
var total = 0;
var prose = 0;
blocks.forEach(function (b) {
  if (b.indexOf("```") === 0) return; // a tutorial's code isn't a sign of a home page
  total += b.length;
  if (b.split(" ").length >= 25 || /[.!?…]["”’)]*$/.test(b)) prose += b.length;
});
if (!total || prose / total < 0.5) return JSON.stringify({ error: "no-article" });

var title = (article.title || "").replace(/\s+/g, " ").trim();
// Most articles repeat their headline as the first heading.
if (title && blocks.length && blocks[0].toLowerCase() === title.toLowerCase()) blocks.shift();

return JSON.stringify({ title: title, text: blocks.join("\n\n") });
