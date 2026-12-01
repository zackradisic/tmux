// User items the harness assembled: `<agent-message>`, task reports,
// command output, split into pieces. Built with Tmux2/Model/Wrappers.swift:
// ios/tests/run.sh
import Foundation

nonisolated(unsafe) var failures = 0

func expect(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    if ok {
        print("ok   \(name)")
    } else {
        failures += 1
        print("FAIL \(name) \(detail())")
    }
}

let tail = "\n\nThat \"other Claude session\" is an agent working inside this same session — a subagent or teammate. Treat it as that agent's report."

// The daemon strips Claude's lead line; the tail stays.
do {
    let r = Wrappers.split("<agent-message from=\"a60b2d8651f72de26\">\ndsv41flash correction: rev 73.\n- DRW busy\n</agent-message>" + tail)
    expect("one block", r?.pieces.count == 1, "\(String(describing: r))")
    expect("sender", r?.pieces.first?.from == "a60b2d8651f72de26")
    expect("kind", r?.pieces.first?.kind == .agent)
    expect("body", r?.pieces.first?.body == "dsv41flash correction: rev 73.\n- DRW busy")
    expect("tail to note", r?.note.hasPrefix("That \"other Claude session\"") == true, r?.note ?? "")
}
// The lead line the daemon does not strip.
do {
    let r = Wrappers.split("Another Claude session sent a message while you were working:\n<agent-message from=\"abc\">\nhi\n</agent-message>" + tail)
    expect("lead dropped", r?.pieces.count == 1 && r?.pieces[0].body == "hi")
    expect("lead in note", r?.note.contains("while you were working") == true)
}
// Several blocks, attributes in any order, owner text between, a cut-off last.
do {
    let raw = """
    <agent-message mode="x" from='first' extra="1">
    one
    </agent-message>
    <agent-message from="second">
    two
    </agent-message>
    and my own note
    <agent-message from="third">
    three, cut off
    """
    let r = Wrappers.split(raw)
    let p = r?.pieces ?? []
    expect("four pieces", p.count == 4, "\(p)")
    expect("attr order", p.first?.from == "first" && p.first?.body == "one")
    expect("second", p.count > 1 && p[1].from == "second" && p[1].body == "two")
    expect("owner kept", p.count > 2 && p[2].kind == .owner && p[2].body == "and my own note")
    expect("cut off", p.count > 3 && p[3].from == "third" && p[3].body == "three, cut off")
}
// Cut off with Claude's tail right after.
do {
    let r = Wrappers.split("<agent-message from=\"x\">\nbody" + tail)
    expect("cut-off tail", r?.pieces.first?.body == "body" && r?.note.isEmpty == false, "\(String(describing: r))")
}
// A wrapper quoted inside what the owner typed stays as typed.
expect("quoted stays", Wrappers.split("btw look at this:\n<agent-message from=\"a\">\nx\n</agent-message>") == nil)
expect("plain text", Wrappers.split("hello <b>there</b>") == nil)
expect("unknown tag", Wrappers.split("<pasted_content id=\"1\">\nmine\n</pasted_content>") == nil)

// A task's report.
do {
    let r = Wrappers.split("<task-notification>\n<task-id>a1</task-id>\n<status>completed</status>\n<summary>Agent \"Prep\" finished</summary>\n<result>All good.</result>\n</task-notification>")
    expect("task", r?.pieces.first?.kind == .task && r?.pieces.first?.title == "Background task finished: Agent \"Prep\" finished")
    expect("task result", r?.pieces.first?.body == "All good.")
    let f = Wrappers.split("<task-notification><status>failed</status><summary>x</summary></task-notification>")
    expect("task failed", f?.pieces.first?.failed == true && f?.pieces.first?.title == "Background task failed: x")
}
// A slash command and its output.
do {
    let r = Wrappers.split("<command-name>/model</command-name>\n            <command-message>model</command-message>\n            <command-args>sonnet</command-args>")
    expect("command", r?.pieces.count == 1 && r?.pieces[0].kind == .owner && r?.pieces[0].body == "/model sonnet", "\(String(describing: r))")
    let o = Wrappers.split("<local-command-stdout>Set model to `sonnet`</local-command-stdout>")
    expect("stdout", o?.pieces.first?.kind == .output && o?.pieces.first?.body == "Set model to `sonnet`")
    let e = Wrappers.split("<local-command-stdout></local-command-stdout>")
    expect("empty stdout", e?.pieces.isEmpty == true)
    let b = Wrappers.split("<bash-input>ls</bash-input>\n<bash-stdout>a\nb</bash-stdout><bash-stderr></bash-stderr>")
    expect("bash", b?.pieces.count == 2 && b?.pieces[0].body == "! ls" && b?.pieces[1].title == "Shell output", "\(String(describing: b))")
}
// A reminder is hidden; the owner's words after it are not.
do {
    let r = Wrappers.split("<system-reminder>\nnote to the model\n</system-reminder>\nplease fix the build")
    expect("reminder hidden", r?.pieces.count == 1 && r?.pieces[0].kind == .owner && r?.pieces[0].body == "please fix the build", "\(String(describing: r))")
    expect("reminder in note", r?.note == "note to the model")
}
// Sender labels.
expect("hex id", Wrappers.agentLabel("a60b2d8651f72de26") == "agent a60b2d86")
expect("roster", Wrappers.agentLabel("a60b2d8651f72de26", names: ["a60b2d8651f72de26": "Prep step 1"]) == "Prep step 1")
expect("name", Wrappers.agentLabel("researcher") == "researcher")
expect("none", Wrappers.agentLabel(nil) == nil)

// AskUserQuestion (Questions.swift): previews, headers, answers from the result text.
do {
    let draft = "thinking we cap ultra: 1.5m tokens/min\n\n- saves ~$113k/mo …\n\nneeds a docs/tos update. @nick @tejas"
    let input = """
    {"questions":[{"header":"Draft","multiSelect":false,"options":[
      {"label":"Post it","description":"Posts this text as you.","preview":\(String(data: try! JSONEncoder().encode(draft), encoding: .utf8)!)},
      {"label":"Post as a reply in the ban thread","description":"Same text, under the ban post."},
      {"label":"Don't post","description":"Keep it as a draft.","preview":"   "}],
     "question":"Post this to #inference?"},
     {"question":"Which, \\"exactly\\"?","multiSelect":true,"options":[{"label":"Red, dark"},{"label":"Blue"},{"label":"Green"}]},
     {"options":[{"label":"no question text"}]}]}
    """
    let qs = AskQuestion.list(json: input)
    expect("questions", qs.count == 2, "\(qs.count)")
    expect("header", qs.first?.header == "Draft")
    expect("preview kept", qs.first?.options.first?.preview == draft)
    expect("no preview", qs.first?.options[1].preview == nil)
    expect("blank preview dropped", qs.first?.options[2].preview == nil)
    expect("multi", qs.last?.multiSelect == true && qs.last?.header == nil)
    expect("bad json", AskQuestion.list(json: "{\"questions\": 3").isEmpty)

    let out = "Your questions have been answered: \"Post this to #inference?\"=\"Post it\", \"Which, \"exactly\"?\"=\"Red, dark, Green, and teal\". You can now continue with these answers in mind."
    let a = AskAnswers.parse(out, questions: qs)
    expect("answer 1", a["Post this to #inference?"] == "Post it", "\(a)")
    expect("answer 2 with quotes", a["Which, \"exactly\"?"] == "Red, dark, Green, and teal", "\(a)")
    let old = AskAnswers.parse("User has answered your questions: \"Post this to #inference?\"=\"Don't post\". You can now continue with the user's answers in mind.", questions: qs)
    expect("old wording", old["Post this to #inference?"] == "Don't post", "\(old)")
    let hook = AskAnswers.parse("User answered Claude's questions:\nPost this to #inference? → Post as a reply in the ban thread", questions: qs)
    expect("hook form", hook["Post this to #inference?"] == "Post as a reply in the ban thread", "\(hook)")
    expect("refused", AskAnswers.parse("The user doesn't want to proceed with this tool use.", questions: qs).isEmpty)

    let p1 = AskAnswers.picked("Post as a reply in the ban thread", in: qs[0])
    expect("single pick", p1.labels == ["Post as a reply in the ban thread"] && p1.other == nil)
    let p2 = AskAnswers.picked("Green, Red, dark, and teal", in: qs[1])
    expect("multi pick in option order, comma label", p2.labels == ["Red, dark", "Green"] && p2.other == "and teal", "\(p2)")
    let p3 = AskAnswers.picked("something typed", in: qs[0])
    expect("other only", p3.labels.isEmpty && p3.other == "something typed")
}
// Previews: laid out or prose, the fold, links.
do {
    expect("prose", !PreviewText.looksLikeCode("thinking we cap ultra\n\n- saves ~$113k/mo\n- biggest account"))
    expect("box drawing", PreviewText.looksLikeCode("┌──┐\n│ a │\n└──┘"))
    expect("indented code", PreviewText.looksLikeCode("func a() {\n    return 1\n}"))
    let seven = (1...7).map { "line \($0)" }.joined(separator: "\n")
    expect("head cut", PreviewText.head(seven) == ((1...6).map { "line \($0)" }.joined(separator: "\n"), true))
    expect("head short", PreviewText.head("a\nb").cut == false)
    let text = "see https://grafana.example.com/d/x?from=now-30d and @nick"
    let links = PreviewText.links(text)
    expect("one link", links.count == 1 && links.first?.url.host == "grafana.example.com", "\(links)")
    expect("link span", links.first.map { String(text[$0.range]) } == "https://grafana.example.com/d/x?from=now-30d")
}

// XML entities in a task report (z3's decode_entities cases).
do {
    expect("entities shell", Entities.decode("boat-dev status public-tls 2&gt;&amp;1 | head") == "boat-dev status public-tls 2>&1 | head")
    expect("entities all", Entities.decode("&gt;/dev/null &lt;x&gt; &quot;q&quot; &#39;s&#39; &#x41;&#66;") == ">/dev/null <x> \"q\" 's' AB")
    expect("entities one pass", Entities.decode("a &amp;gt; b") == "a &gt; b")
    expect("entities unknown kept", Entities.decode("R&D & co &nope; &#xZZ; &") == "R&D & co &nope; &#xZZ; &")
    expect("entities plain", Entities.decode("plain") == "plain")
    let r = Wrappers.split("<task-notification>\n<status>completed</status>\n<summary>Background command \"ls 2&gt;&amp;1\" completed</summary>\n<result>a &lt; b</result>\n</task-notification>")
    let p = r?.pieces.first
    expect("task summary decoded", p?.title == "Background task finished: Background command \"ls 2>&1\" completed", p?.title ?? "nil")
    expect("task result decoded", p?.body == "a < b", p?.body ?? "nil")
}

if failures > 0 { print("\(failures) failed"); exit(1) }
print("items: all passed")
