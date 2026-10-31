import Foundation

/// One entry of a conversation, as `tmux2-app` normalizes it. A later
/// update with the same key replaces it: that is how a tool call gets its
/// result.
struct Item: Identifiable, Hashable {
    var key: String
    var kind: String
    var text: String?
    var name: String?
    var input: String?
    var output: String?
    var state: String?

    var id: String { key }

    init?(_ json: [String: Any]) {
        guard let key = json["key"] as? String, let kind = json["kind"] as? String else { return nil }
        self.key = key
        self.kind = kind
        text = json["text"] as? String
        name = json["name"] as? String
        output = json["output"] as? String
        state = json["state"] as? String
        if let value = json["input"], !(value is NSNull),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            input = String(data: data, encoding: .utf8)
        }
    }

    /// The one line a collapsed tool call shows.
    var summary: String {
        guard let input, let data = input.data(using: .utf8),
              let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        for field in ["description", "command", "file_path", "pattern", "url", "prompt"] {
            if let value = map[field] as? String { return value }
        }
        return ""
    }
}
