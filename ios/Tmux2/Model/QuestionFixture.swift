#if DEBUG
import Foundation

/// TMUX2_TEST_ASKFIX=1 against the fake daemon: canned AskUserQuestion
/// shapes it does not serve. The "plan the hub" row (5555…) gets a pending
/// request with previews and several questions; "observer-no-inbox"
/// (3333…, needs input with no request) gets an answered question and one
/// still open in its terminal at the end of its transcript.
enum QuestionFixture {
    static var on: Bool { ProcessInfo.processInfo.environment["TMUX2_TEST_ASKFIX"] != nil }

    static let draft = """
    thinking we cap ultra: 1.5m tokens/min + 300m tokens/day per account, cached tokens count toward both

    - saves ~$113k/mo at current usage (https://grafana.example.com/d/ultra-caps?from=now-30d)
    - biggest single account drops from 41% of ultra traffic to 9%
    - 3 accounts hit the daily cap on an average day, 11 on the worst day last month
    - none of the 20 enterprise accounts come near either limit

    needs a docs/tos update since we said cached doesn't count. @nick @tejas what do you think?
    """

    static let mockup = """
    ┌──────────────────────────────┐
    │ Ultra · usage this minute    │
    │ ████████████░░░░ 1.2m / 1.5m │
    │ today      212m / 300m       │
    └──────────────────────────────┘
    """

    static let questions: [[String: Any]] = [
        ["question": "Post this to #inference?", "header": "Draft", "multiSelect": false,
         "options": [
            ["label": "Post it", "description": "Posts this text as you, as a new message in #inference.", "preview": draft],
            ["label": "Post as a reply in the ban thread", "description": "Same text, posted under the ban post instead of as a new message."],
            ["label": "Don't post", "description": "Keep it as a draft."]]],
        ["question": "Which usage widget should the dashboard show?", "header": "Widget", "multiSelect": false,
         "options": [
            ["label": "Bar and daily total", "description": "One bar for the minute, a line for the day.", "preview": mockup],
            ["label": "Numbers only", "preview": "1.2m / 1.5m this minute\n212m / 300m today"]]],
        ["question": "Who else should see it first?", "header": "Reviewers", "multiSelect": true,
         "options": [["label": "Nick"], ["label": "Tejas"], ["label": "Nobody, just post"]]],
    ]

    static let request: [String: Any] = [
        "id": "req-fixture-q", "kind": "question", "tool": "AskUserQuestion",
        "questions": questions, "input": ["questions": questions],
    ]

    static var items: [Item] {
        let answered = Array(questions.prefix(2))
        let raw: [[String: Any]] = [
            ["key": "fx-a1", "kind": "assistant", "model": "claude-opus-5-5", "text": "Here is the draft before I post it."],
            ["key": "fx-q1", "kind": "tool", "name": "AskUserQuestion", "state": "done",
             "input": ["questions": answered],
             "output": "Your questions have been answered: \"Post this to #inference?\"=\"Post it\", "
                + "\"Which usage widget should the dashboard show?\"=\"Show both, numbers on the phone\". "
                + "You can now continue with these answers in mind."],
            ["key": "fx-a2", "kind": "assistant", "model": "claude-opus-5-5", "text": "Posted. One more before I touch the docs."],
            ["key": "fx-q2", "kind": "tool", "name": "AskUserQuestion", "state": "running",
             "input": ["questions": [questions[2]]]],
        ]
        return raw.compactMap(Item.init)
    }
}
#endif
