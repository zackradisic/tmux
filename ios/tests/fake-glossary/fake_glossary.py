#!/usr/bin/env python3
"""The fake agenthubd (~/Code/agenthub/tools/fake-daemon) with a seeded
glossary and a slow `term_define`, for the phone's Terms screens, without
editing that file:

    AGENTHUB_SOCK=/tmp/z3ios-fake.sock python3 -I ios/tests/fake-glossary/fake_glossary.py

The fake implements the Glossary ops itself (PROTOCOL.md "Glossary", in
memory, every agent and cwd with the local root /fake/repo); this only puts
a few global and local terms in, matching words in the canned
transcripts and the notes the fake seeds, and makes `term_define` take
FAKE_DEFINE_DELAY seconds (default 3) so the form's "drafting…" shows.
FAKE_DAEMON overrides where fake_agenthubd.py is found. Nothing is written
to disk.
"""
import asyncio
import importlib.util
import os
import sys
import time

path = os.environ.get("FAKE_DAEMON") or os.path.expanduser("~/Code/agenthub/tools/fake-daemon/fake_agenthubd.py")
spec = importlib.util.spec_from_file_location("fake_agenthubd", path)
fake = importlib.util.module_from_spec(spec)
sys.modules["fake_agenthubd"] = fake
spec.loader.exec_module(fake)

# FAKE_HOME: where `~` resolves for `file` (the phone reads ~/z3/state.toml
# through it), so a test reads a fake z3 state, never the real one.
if os.environ.get("FAKE_HOME"):
    fake.HOME = os.environ["FAKE_HOME"]

t = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
fake.HUB.__dict__["glossary"] = {"rev": 0, "warnings": [], "local": [
    # The repo's own glossary (the fake gives every agent and cwd the root
    # /fake/repo): "stale" only here, and "backoff" overriding the global one.
    {"id": "t-stale", "term": "stale", "match": [{"lit": "stale"}],
     "def": "Rows shown from the cache until the snapshot is current again (this repo's meaning).",
     "created": t, "updated": t},
    {"id": "t-backoff-local", "term": "backoff", "match": [{"lit": "backoff"}],
     "def": "In this repo: 0.25 s doubling to 5 s, reset after a clean read.", "created": t, "updated": t},
], "global": [
    {"id": "t-backoff", "term": "backoff", "match": [{"lit": "backoff"}, {"lit": "doubling delay"}],
     "def": "The wait between reconnect attempts, **doubled** after each failure and capped, "
            "so a dead peer is not hammered.",
     "source": {"agent": "claude:99999999-aaaa-4bbb-8ccc-000000000009", "project": "agenthub"},
     "created": t, "updated": t},
    {"id": "t-snapshot", "term": "snapshot", "match": [{"lit": "snapshot"}],
     "def": "The full `list` reply a client takes before it follows events; after a gap it lists again.",
     "created": t, "updated": t},
    {"id": "t-tla", "term": "tla link", "match": [{"re": r"tla-[a-z]+"}],
     "def": "A linked node (the fake's is `tla-fake`): its rows come through this daemon.",
     "created": t, "updated": t},
    {"id": "t-gpm", "term": "GPM", "match": [{"lit": "GPM"}], "case": True,
     "def": "Gallons per minute: the flow through a loop.", "created": t, "updated": t},
    {"id": "t-pumphead", "term": "pump head", "match": [{"lit": "pump head"}, {"lit": "head"}],
     "def": "The pressure a pump adds, in feet of water.", "created": t, "updated": t},
]}

# Shell code blocks for the Run button (ShellViews): a labelled one with a
# prompt, an unlabelled command and a block that is not a command.
fake.HUB.transcripts["claude:99999999-aaaa-4bbb-8ccc-000000000009"].append(
    {"key": "a-shell", "kind": "assistant", "model": "claude-opus-5-5",
     "text": "Run the suite, then look at the tree:\n\n```bash\n$ cargo test -p parser\n```\n\n"
             "```\nls -la Sources\n```\n\nThe config it reads:\n\n```\nretries = 5\n```"})

_handle = fake.Client.handle


async def handle(self, req):
    if req.get("op") == "term_define":
        await asyncio.sleep(float(os.environ.get("FAKE_DEFINE_DELAY", "3")))
    result = await _handle(self, req)
    if req.get("op") == "fork" and isinstance(result, dict):
        # The fake's fork pops `ended_ms`/`reason`, which its live() then
        # indexes (KeyError on the next hello): put them back as None.
        row = fake.HUB.agents.get(result.get("agent"))
        if row is not None:
            row.setdefault("ended_ms", None)
            row.setdefault("reason", None)
    return result


fake.Client.handle = handle

if __name__ == "__main__":
    try:
        asyncio.run(fake.main())
    except KeyboardInterrupt:
        pass
