// Turns the page it runs in into text for "Read This Page".
//
// Not a standalone script: PageReader.swift wraps Readability.js and this file
// in one function, so this is that function's body and its `return` hands a
// JSON string back to AppleScript or WKWebView: { title, text, blocks } on
// success, { error } when the page has no article. `blocks` keeps the page's
// structure for the reader window: [{ k: "h" | "p" | "li" | "code", t }].
//
// Readability is the engine behind Firefox's Reader View, the same one the
// Distill extension uses. It returns the article as DOM rather than HTML
// (the `serializer` option) because pages with a Trusted Types policy, Google's
// among them, throw on any innerHTML assignment.

// React streams slow parts of a page (on Next.js sites, often the whole
// article) as `<div hidden id="S:n">` and moves each into its placeholder
// `B:n` on the next animation frame. A background tab or an off-screen view
// may never get that frame, and Readability skips hidden elements, so the copy
// is given the swap React would have made. (`P:n` slots are filled at once in
// a browser; they are handled too so a copy taken before scripts ran works.)
var page = document.cloneNode(true);
var streamed = page.querySelectorAll('div[hidden][id^="S:"]');
for (var i = 0; i < streamed.length; i++) {
  var segment = streamed[i];
  var n = segment.id.slice(2);
  var slot = page.getElementById("B:" + n) || page.getElementById("P:" + n);
  if (!slot || !slot.parentNode) continue;
  while (segment.firstChild) slot.parentNode.insertBefore(segment.firstChild, slot);
  slot.parentNode.removeChild(slot);
  segment.parentNode.removeChild(segment);
}

var article;
try {
  article = new Readability(page, {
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
var kind = "p";
var done = false;

function flush() {
  // Table cells end in ", " so a row reads as a list; drop the last one.
  var text = line.replace(/\s+/g, " ").replace(/[\s,]+$/, "").trim();
  if (text) blocks.push({ k: kind, t: text });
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
      blocks.push({ k: "code", t: child.textContent.replace(/^\n+|\n+$/g, "") });
      continue;
    }
    if (tag === "TD" || tag === "TH") { walk(child); line += ", "; continue; }
    if (BLOCK.test(tag)) {
      flush();
      var outer = kind;
      if (/^H[1-6]$/.test(tag)) kind = "h";
      else if (tag === "LI" || tag === "DT" || tag === "DD") kind = "li";
      walk(child);
      flush();
      kind = outer;
      continue;
    }
    walk(child);
  }
}

walk(article.content);
flush();

// "See also" links, share prompts and author names trail many articles once
// their heading is gone. Real paragraphs are longer than this.
function isTrailingJunk(b) { return b.k !== "code" && b.t.split(" ").length < 8; }
while (blocks.length && isTrailingJunk(blocks[blocks.length - 1])) blocks.pop();

// A home page or section front simplifies to headlines, bylines and labels.
// Reading those is noise, so when most of the text isn't sentences, report
// that there's no article. A sentence is anything that ends like one or is
// long: newsletters often give each short sentence its own paragraph.
var total = 0;
var prose = 0;
blocks.forEach(function (b) {
  if (b.k === "code") return; // a tutorial's code isn't a sign of a home page
  total += b.t.length;
  if (b.t.split(" ").length >= 25 || /[.!?…]["”’)]*$/.test(b.t)) prose += b.t.length;
});
if (!total || prose / total < 0.5) return JSON.stringify({ error: "no-article" });

var title = (article.title || "").replace(/\s+/g, " ").trim();
// Most articles repeat their headline as the first heading.
if (title && blocks.length && blocks[0].t.toLowerCase() === title.toLowerCase()) blocks.shift();

// Code is fenced in the plain text so SpeechTextCleaner announces it.
var text = blocks.map(function (b) {
  return b.k === "code" ? "```\n" + b.t + "\n```" : b.t;
}).join("\n\n");
return JSON.stringify({ title: title, text: text, blocks: blocks });
