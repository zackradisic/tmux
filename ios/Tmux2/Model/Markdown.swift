import Foundation

/// The blocks an agent's reply is made of. Foundation only parses inline
/// markdown, so the lines are split here and each span goes through it.
enum MarkdownBlock: Hashable {
    /// The info string of each fenced code block, in order (the n-th is the
    /// n-th `.code` block `parse` makes): its first word, lowercased, ""
    /// when the fence has none. Scanned as `parse` scans fences.
    static func fenceLanguages(_ text: String) -> [String] {
        var out: [String] = []
        var inside = false
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("```") else { continue }
            if inside { inside = false; continue }
            inside = true
            let info = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
            out.append(String(info.split(separator: " ").first ?? "").lowercased())
        }
        return out
    }

    case heading(level: Int, text: String)
    case paragraph(String)
    case code(String)
    case item(marker: String, depth: Int, text: String)
    case quote(String)
    case table([[String]])
    case rule

    static func parse(_ source: String) -> [MarkdownBlock] {
        let lines = source.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var prose: [String] = []
        var at = 0
        // The list item still open: lines that follow it, wrapped or
        // indented under it, belong to it until a blank line or another
        // block.
        var openItem = false
        // After a blank line inside a list, a line indented under the item
        // continues it as a second paragraph.
        var blankAfterItem = false

        func flush() {
            if !prose.isEmpty { blocks.append(.paragraph(prose.joined(separator: " "))) }
            prose = []
        }

        while at < lines.count {
            let line = lines[at]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            at += 1
            let indent = line.prefix(while: { $0 == " " || $0 == "\t" }).count
            let isItem = line.firstMatch(of: #/^(\s*)([-*+]|\d+[.)])\s+(.*)$/#) != nil
            let startsBlock = trimmed.hasPrefix("```") || trimmed.hasPrefix("#") || trimmed.hasPrefix(">")
                || trimmed.hasPrefix("|") || trimmed.wholeMatch(of: #/(-{3,}|\*{3,}|_{3,})/#) != nil
            if !trimmed.isEmpty, !isItem, !startsBlock,
               openItem || (blankAfterItem && indent >= 2),
               case .item(let marker, let depth, let text)? = blocks.last {
                blocks[blocks.count - 1] = .item(marker: marker, depth: depth,
                                                 text: text + (openItem ? " " : "\n\n") + trimmed)
                openItem = true
                blankAfterItem = false
                continue
            }
            let wasOpen = openItem
            openItem = false
            blankAfterItem = false
            if trimmed.hasPrefix("```") {
                flush()
                var code: [String] = []
                // A reply still streaming may not have closed its fence yet.
                while at < lines.count, !lines[at].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[at])
                    at += 1
                }
                at += 1
                blocks.append(.code(code.joined(separator: "\n")))
            } else if trimmed.isEmpty {
                flush()
                blankAfterItem = wasOpen || blankAfterItem
            } else if let match = trimmed.firstMatch(of: #/^(#{1,6})\s+(.*)$/#) {
                flush()
                blocks.append(.heading(level: match.1.count, text: String(match.2)))
            } else if trimmed.wholeMatch(of: #/(-{3,}|\*{3,}|_{3,})/#) != nil {
                flush()
                blocks.append(.rule)
            } else if let match = line.firstMatch(of: #/^(\s*)([-*+]|\d+[.)])\s+(.*)$/#) {
                flush()
                let bullet = match.2.first?.isNumber == true ? String(match.2) : "•"
                blocks.append(.item(marker: bullet, depth: match.1.count / 2, text: String(match.3)))
                openItem = true
            } else if trimmed.hasPrefix(">") {
                flush()
                blocks.append(.quote(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)))
            } else if trimmed.contains("|"), at < lines.count, isDivider(lines[at]) {
                flush()
                var rows = [cells(trimmed)]
                at += 1
                while at < lines.count, lines[at].contains("|") {
                    rows.append(cells(lines[at]))
                    at += 1
                }
                blocks.append(.table(rows))
            } else {
                prose.append(trimmed)
            }
        }
        flush()
        return blocks
    }

    private static func isDivider(_ line: String) -> Bool {
        line.contains("-") && line.wholeMatch(of: #/[\s|:\-]+/#) != nil
    }

    private static func cells(_ line: String) -> [String] {
        var row = line.trimmingCharacters(in: .whitespaces)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|") { row.removeLast() }
        return row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

/// What a picture or video path in an agent's text is, by its extension.
enum MediaKind: String, Sendable { case image, video }

/// File paths an agent names in its text (`~/Desktop/trees.png`,
/// `out/frame.png`, a bare `shot.png`), turned into links the app opens
/// through the daemon's `file` op. Only paths ending in a picture or video
/// extension count. Absolute, `~` and relative paths all do; the daemon
/// resolves a relative one against the agent's cwd.
enum MediaPath {
    static let images: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic"]
    static let videos: Set<String> = ["mp4", "mov", "webm", "m4v"]
    static let scheme = "z3file"

    static func kind(_ path: String) -> MediaKind? {
        guard let dot = path.lastIndex(of: "."), path.index(after: dot) < path.endIndex else { return nil }
        let ext = path[path.index(after: dot)...].lowercased()
        if images.contains(ext) { return .image }
        if videos.contains(ext) { return .video }
        return nil
    }

    /// The link a path becomes: `z3file://f?p=<path, percent-encoded>`.
    static func url(_ path: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/")
        return "\(scheme)://f?p=" + (path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path)
    }

    static func path(from url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "p" }?.value
    }

    /// A path standing alone in prose: an optional `~`, `.` or `..`, an
    /// optional leading slash, directories, then a name with a media
    /// extension. Not inside a word, a URL (`://x/a.png`) or a longer
    /// name (`a.png.bak`).
    private static let bare = try! NSRegularExpression(
        pattern: #"(?<![\w/~.\-:@%\\])((?:~|\.\.?)?/?(?:(?:[\w.@+\-]|\\ )+/)*[\w@+\-](?:[\w.@+\-]|\\ )*\.(?:png|jpe?g|gif|webp|heic|mp4|mov|webm|m4v))(?![\w/\-]|\.\w)"#,
        options: [.caseInsensitive])

    /// Bare paths in plain text (prose without code spans or links, or a
    /// code block's text), with their ranges.
    static func bareMatches(_ text: String) -> [(Range<String.Index>, String)] {
        bare.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range(at: 1), in: text) else { return nil }
            // A shell-escaped space (`tall\ shot.png`) is a space in the name.
            return (range, text[range].replacingOccurrences(of: "\\ ", with: " "))
        }
    }

    /// A code span's or link target's whole text as a path. Spaces are
    /// fine here, but not a command that names a path (`open ~/a.png`):
    /// with spaces, no later word may start like a path or a flag.
    static func whole(_ text: String) -> String? {
        let path = text.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty, kind(path) != nil, !path.contains("\n"), !path.contains("://"),
              !path.contains("`") else { return nil }
        let words = path.split(separator: " ")
        if words.count > 1, words.dropFirst().contains(where: { word in
            ["/", "~", "-", "./", "../", "|", ">", "<"].contains { word.hasPrefix($0) }
        }) || words.dropLast().contains(where: { kind(String($0)) != nil }) { return nil }
        // A name needs something before its extension: `.png` alone is not a file.
        if let dot = path.lastIndex(of: "."), dot == path.startIndex || path[path.index(before: dot)] == "/" { return nil }
        return path
    }

    /// Inline markdown with every media path made a link (a code span
    /// keeps its look inside the link), and the paths in the order they
    /// appear, each once.
    static func linkify(_ text: String) -> (text: String, paths: [String]) {
        var out = ""
        var paths: [String] = []
        func note(_ path: String) { if !paths.contains(path) { paths.append(path) } }
        var plain = ""
        func flushPlain() {
            var last = plain.startIndex
            for (range, path) in bareMatches(plain) {
                out += plain[last..<range.lowerBound]
                out += "[\(plain[range])](\(url(path)))"
                note(path)
                last = range.upperBound
            }
            out += plain[last...]
            plain = ""
        }
        let chars = Array(text)
        var at = 0
        while at < chars.count {
            let c = chars[at]
            if c == "\\", at + 1 < chars.count {
                plain.append(c); plain.append(chars[at + 1]); at += 2; continue
            }
            if c == "`" {
                // A code span: the same run of backticks closes it.
                var run = 0
                while at + run < chars.count, chars[at + run] == "`" { run += 1 }
                var close = at + run
                var found: Int?
                while close < chars.count {
                    if chars[close] == "`" {
                        var n = 0
                        while close + n < chars.count, chars[close + n] == "`" { n += 1 }
                        if n == run { found = close; break }
                        close += n
                    } else { close += 1 }
                }
                if let found {
                    flushPlain()
                    let span = String(chars[at..<(found + run)])
                    let inner = String(chars[(at + run)..<found])
                    if let path = whole(inner) {
                        out += "[\(span)](\(url(path)))"
                        note(path)
                    } else {
                        out += span
                    }
                    at = found + run
                    continue
                }
                plain += String(chars[at..<(at + run)])
                at += run
                continue
            }
            if c == "[", let link = parseLink(chars, at) {
                flushPlain()
                let target = link.target.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
                if let path = whole(target) {
                    out += "[\(link.label)](\(url(path)))"
                    note(path)
                } else {
                    out += String(chars[at..<link.end])
                }
                at = link.end
                continue
            }
            plain.append(c)
            at += 1
        }
        flushPlain()
        return (out, paths)
    }

    /// `[label](target)` starting at `start`: the label, the target and
    /// where it ends. Brackets and parentheses nest.
    private static func parseLink(_ chars: [Character], _ start: Int) -> (label: String, target: String, end: Int)? {
        var depth = 0
        var at = start
        var labelEnd: Int?
        while at < chars.count {
            if chars[at] == "[" { depth += 1 }
            if chars[at] == "]" { depth -= 1; if depth == 0 { labelEnd = at; break } }
            if chars[at] == "\n" { return nil }
            at += 1
        }
        guard let labelEnd, labelEnd + 1 < chars.count, chars[labelEnd + 1] == "(" else { return nil }
        var paren = 0
        at = labelEnd + 1
        while at < chars.count {
            if chars[at] == "(" { paren += 1 }
            if chars[at] == ")" { paren -= 1; if paren == 0 { break } }
            at += 1
        }
        guard at < chars.count else { return nil }
        return (String(chars[(start + 1)..<labelEnd]), String(chars[(labelEnd + 2)..<at]), at + 1)
    }

    /// Paths in a code block: bare ones, and a line that is a path with
    /// spaces in it.
    static func inCode(_ text: String) -> [String] {
        var paths: [String] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.contains(" "), trimmed.hasPrefix("/") || trimmed.hasPrefix("~"), let path = whole(trimmed) {
                if !paths.contains(path) { paths.append(path) }
                continue
            }
            for (_, path) in bareMatches(String(line)) where !paths.contains(path) { paths.append(path) }
        }
        return paths
    }
}

extension MarkdownBlock {
    /// The blocks with media paths linked, and each block's paths (a
    /// code block's are found, not linked: its text stays plain).
    static func linkingMedia(_ blocks: [MarkdownBlock]) -> (blocks: [MarkdownBlock], paths: [[String]]) {
        var out: [MarkdownBlock] = []
        var all: [[String]] = []
        for block in blocks {
            switch block {
            case .heading(let level, let text):
                let l = MediaPath.linkify(text); out.append(.heading(level: level, text: l.text)); all.append(l.paths)
            case .paragraph(let text):
                let l = MediaPath.linkify(text); out.append(.paragraph(l.text)); all.append(l.paths)
            case .item(let marker, let depth, let text):
                let l = MediaPath.linkify(text); out.append(.item(marker: marker, depth: depth, text: l.text)); all.append(l.paths)
            case .quote(let text):
                let l = MediaPath.linkify(text); out.append(.quote(l.text)); all.append(l.paths)
            case .table(let rows):
                out.append(.table(rows.map { $0.map { MediaPath.linkify($0).text } })); all.append([])
            case .code(let text):
                out.append(block); all.append(MediaPath.inCode(text))
            case .rule:
                out.append(block); all.append([])
            }
        }
        return (out, all)
    }
}
