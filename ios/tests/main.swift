// Checks MarkdownBlock.parse (Tmux2/Model/Markdown.swift) without the app:
//   ios/tests/run.sh
import Foundation

nonisolated(unsafe) var failures = 0

func check(_ name: String, _ source: String, _ expected: [MarkdownBlock]) {
    let got = MarkdownBlock.parse(source)
    if got != expected {
        failures += 1
        print("FAIL \(name)\n  expected: \(expected)\n  got:      \(got)")
    } else {
        print("ok   \(name)")
    }
}

// The reply that showed the bug: wrapped item text (two-space
// continuation) after bold lead-ins and inline code.
check("wrapped item with inline code and bold lead-in", """
Other things that aren't on GitHub:
- **The C++ port:** the C++ version is the one Bun uses.
- **The benchmark files:** `main` contains no generator scripts for the benchmark inputs (k8s, quoted,
  flow). When I asked the devbox agent to push those earlier, it didn't happen.
- **The trampoline (no tail calls) patch:** it only exists as a scratch worktree on the devbox, with
  no commit.

The devbox working tree is clean.
""", [
    .paragraph("Other things that aren't on GitHub:"),
    .item(marker: "•", depth: 0, text: "**The C++ port:** the C++ version is the one Bun uses."),
    .item(marker: "•", depth: 0, text: "**The benchmark files:** `main` contains no generator scripts for the benchmark inputs (k8s, quoted, flow). When I asked the devbox agent to push those earlier, it didn't happen."),
    .item(marker: "•", depth: 0, text: "**The trampoline (no tail calls) patch:** it only exists as a scratch worktree on the devbox, with no commit."),
    .paragraph("The devbox working tree is clean."),
])

check("lazy continuation without indent", """
1. first line
continues here
2. second
""", [
    .item(marker: "1.", depth: 0, text: "first line continues here"),
    .item(marker: "2.", depth: 0, text: "second"),
])

check("nested lists", """
- top
  - nested with `code`
    - deeper
  wrapped onto the nested item
- back to top
""", [
    .item(marker: "•", depth: 0, text: "top"),
    .item(marker: "•", depth: 1, text: "nested with `code`"),
    .item(marker: "•", depth: 2, text: "deeper wrapped onto the nested item"),
    .item(marker: "•", depth: 0, text: "back to top"),
])

check("indented paragraph after a blank line stays in the item", """
- item

  second paragraph of it
- next
""", [
    .item(marker: "•", depth: 0, text: "item\n\nsecond paragraph of it"),
    .item(marker: "•", depth: 0, text: "next"),
])

check("unindented paragraph after a blank line ends the list", """
- item

Paragraph.
""", [
    .item(marker: "•", depth: 0, text: "item"),
    .paragraph("Paragraph."),
])

check("a heading, quote, fence or table right after an item is its own block", """
- item
## Heading
- item
> quote
- item
```
code
```
- item
| a | b |
|---|---|
| 1 | 2 |
""", [
    .item(marker: "•", depth: 0, text: "item"),
    .heading(level: 2, text: "Heading"),
    .item(marker: "•", depth: 0, text: "item"),
    .quote("quote"),
    .item(marker: "•", depth: 0, text: "item"),
    .code("code"),
    .item(marker: "•", depth: 0, text: "item"),
    .table([["a", "b"], ["1", "2"]]),
])

func paths(_ name: String, _ source: String, _ expected: [String]) {
    let got = MediaPath.linkify(source).paths
    if got != expected {
        failures += 1
        print("FAIL \(name)\n  expected: \(expected)\n  got:      \(got)")
    } else {
        print("ok   \(name)")
    }
}

func linked(_ name: String, _ source: String, _ expected: String) {
    let got = MediaPath.linkify(source).text
    if got != expected {
        failures += 1
        print("FAIL \(name)\n  expected: \(expected)\n  got:      \(got)")
    } else {
        print("ok   \(name)")
    }
}

// The owner's example: paths as inline code at the start of list items.
paths("code span at an item's start", "`~/Desktop/part16-trees-before.png`: the trees as they are", ["~/Desktop/part16-trees-before.png"])
linked("a code span keeps its look inside the link", "`~/a b.png`: x",
       "[`~/a b.png`](z3file://f?p=~/a%20b.png): x")
paths("absolute, relative and bare in prose", "Saved /tmp/x/frame.png, out/frame_2.JPG and shot.png.", ["/tmp/x/frame.png", "out/frame_2.JPG", "shot.png"])
paths("dot-relative paths", "see ./render.webp and ../clips/run.mp4", ["./render.webp", "../clips/run.mp4"])
paths("videos", "the clip is ~/Movies/demo.mov (12 MB)", ["~/Movies/demo.mov"])
paths("a markdown link to a file", "[the render](out/render.png) and [site](https://x.com/a.png)", ["out/render.png"])
paths("no URLs", "https://example.com/img/cat.png and http://h/a.mp4", [])
paths("no bare words or lone extensions", "PNG files, .png, the png format, a.png.bak, image/png", [])
paths("no spaces outside code", "My Shot 1.png is here", ["1.png"])
paths("spaces inside a code span", "`~/Desktop/Screen Shot 2026.png`", ["~/Desktop/Screen Shot 2026.png"])
paths("a command in a code span is not a path", "`open ~/a.png` then `cp a.png b.png`", [])
paths("a shell-escaped space", "at /tmp/m/tall\\ shot.png now", ["/tmp/m/tall shot.png"])
paths("each path once", "`a.png` and a.png", ["a.png"])
paths("bold around a bare path", "**shot.png** done", ["shot.png"])
paths("not inside an email or word", "me@host.png-ish x_y.gifted", [])
if MediaPath.inCode("$ ls\nout/a.png  out/b.mp4\n/Users/z/My Pics/c.jpg") != ["out/a.png", "out/b.mp4", "/Users/z/My Pics/c.jpg"] {
    failures += 1; print("FAIL code block paths: \(MediaPath.inCode("$ ls\nout/a.png  out/b.mp4\n/Users/z/My Pics/c.jpg"))")
} else { print("ok   code block paths") }
if MediaPath.path(from: URL(string: MediaPath.url("~/a (1)&b.png"))!) != "~/a (1)&b.png" {
    failures += 1; print("FAIL url round trip")
} else { print("ok   url round trip") }

if failures > 0 {
    print("\(failures) failed")
    exit(1)
}
print("all passed")
