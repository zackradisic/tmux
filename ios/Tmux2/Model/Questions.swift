import Foundation

/// One of AskUserQuestion's options. `preview` is text the user reads to
/// choose (a draft message, a snippet, an ASCII mockup): shown as written.
struct AskOption: Hashable {
    var label: String
    var description: String?
    var preview: String?
}

/// One of AskUserQuestion's questions, as the tool's input gives them: the
/// same shape in a pending request (agenthubd's `request.questions`) and in
/// the transcript's tool call.
struct AskQuestion: Hashable {
    var question: String
    var header: String?
    var options: [AskOption]
    var multiSelect: Bool

    /// The `questions` array; questions without text are dropped.
    static func list(_ value: Any?) -> [AskQuestion] {
        ((value as? [[String: Any]]) ?? []).compactMap { q in
            guard let text = q["question"] as? String else { return nil }
            let options = ((q["options"] as? [[String: Any]]) ?? []).compactMap { o -> AskOption? in
                guard let label = o["label"] as? String else { return nil }
                return AskOption(label: label, description: nonEmpty(o["description"]), preview: nonEmpty(o["preview"]))
            }
            return AskQuestion(question: text, header: nonEmpty(q["header"]), options: options,
                               multiSelect: q["multiSelect"] as? Bool ?? false)
        }
    }

    /// From a tool call's input as JSON text (`{"questions": [...]}`).
    static func list(json: String?) -> [AskQuestion] {
        guard let data = json?.data(using: .utf8),
              let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return list(map["questions"])
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}

/// What AskUserQuestion's result says was answered.
enum AskAnswers {
    /// Each question's answer as the result text names it. Claude Code
    /// writes `Your questions have been answered: "<question>"="<answer>",
    /// "<question>"="<answer>". You can now continue …` (older versions:
    /// "User has answered your questions: …"); quotes inside are not
    /// escaped, so each answer runs to the next known question or the end.
    /// The hook's form, "<question> → <answer>", one per line, is read too.
    static func parse(_ output: String, questions: [AskQuestion]) -> [String: String] {
        var found: [(question: String, start: String.Index, end: String.Index)] = []
        for q in questions {
            if let r = output.range(of: "\"\(q.question)\"=\"") {
                found.append((q.question, r.lowerBound, r.upperBound))
            }
        }
        found.sort { $0.start < $1.start }
        var answers: [String: String] = [:]
        for (i, hit) in found.enumerated() {
            var stop = output.endIndex
            if i + 1 < found.count {
                stop = found[i + 1].start
                // `", ` before the next question.
                let head = output[hit.end..<stop]
                if let sep = head.range(of: "\", ", options: .backwards) { stop = sep.lowerBound }
            } else if let close = output.range(of: "\". You can now", range: hit.end..<output.endIndex) {
                stop = close.lowerBound
            } else if let close = output.range(of: "\"", options: .backwards, range: hit.end..<output.endIndex) {
                stop = close.lowerBound
            }
            answers[hit.question] = String(output[hit.end..<max(stop, hit.end)])
        }
        for q in questions where answers[q.question] == nil {
            if let r = output.range(of: "\(q.question) → ") {
                let rest = output[r.upperBound...]
                answers[q.question] = String(rest.prefix { $0 != "\n" }).trimmingCharacters(in: .whitespaces)
            }
        }
        return answers
    }

    /// Which options an answer picks, in option order, and what is left
    /// over: text the user typed ("Other"). A multi-select answer, and the
    /// app's own "label, typed text", join with ", "; labels may hold one.
    static func picked(_ answer: String, in question: AskQuestion) -> (labels: [String], other: String?) {
        let labels = question.options.map(\.label)
        if labels.contains(answer) { return ([answer], nil) }
        let tokens = answer.components(separatedBy: ", ")
        var chosen: Set<String> = []
        var rest: [String] = []
        var i = 0
        while i < tokens.count {
            var matched = false
            for j in stride(from: tokens.count - 1, through: i, by: -1) {
                let candidate = tokens[i...j].joined(separator: ", ")
                if labels.contains(candidate) {
                    chosen.insert(candidate)
                    i = j + 1
                    matched = true
                    break
                }
            }
            if !matched { rest.append(tokens[i]); i += 1 }
        }
        let other = rest.joined(separator: ", ").trimmingCharacters(in: .whitespacesAndNewlines)
        return (labels.filter(chosen.contains), other.isEmpty ? nil : other)
    }
}

/// An option's preview: plain text, line breaks kept, links found.
enum PreviewText {
    /// Lines a preview shows before "Show all".
    static let foldLines = 6

    static func lines(_ text: String) -> [Substring] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
    }

    /// Text drawn as laid out (a mockup, a snippet): its lines are not
    /// wrapped, they scroll sideways. Box drawing, or mostly indented or
    /// code-punctuated lines.
    static func looksLikeCode(_ text: String) -> Bool {
        let boxes = "─│┌┐└┘├┤┬┴┼═║╔╗╚╝╠╣╦╩╬▀▄█▌▐░▒▓"
        if text.contains(where: { boxes.contains($0) }) { return true }
        if text.contains("```") { return true }
        let body = lines(text).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard body.count >= 2 else { return false }
        let shaped = body.filter { line in
            line.hasPrefix("    ") || line.hasPrefix("\t")
                || ["{", "}", ";", ");", "=>", "->"].contains { line.trimmingCharacters(in: .whitespaces).hasSuffix($0) }
                || line.hasPrefix("+--") || line.hasPrefix("|")
        }
        return shaped.count * 2 >= body.count
    }

    /// The first `foldLines` lines, for a laid-out preview folded.
    static func head(_ text: String) -> (text: String, cut: Bool) {
        let all = lines(text)
        guard all.count > foldLines else { return (text, false) }
        return (all.prefix(foldLines).joined(separator: "\n"), true)
    }

    /// Where the URLs are, for links.
    static func links(_ text: String) -> [(range: Range<String.Index>, url: URL)] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        return detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let url = match.url, let range = Range(match.range, in: text),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return (range, url)
        }
    }
}
