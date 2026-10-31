# tmux2 for iOS

A native client for tmux2. The views run on the phone; providers stay on each
server. Nothing is sent to move a cursor, search or scroll.

    Tmux2 app ── ssh exec ──> tmux2-app ── control mode ──> plugin bridge

`plugin-host/tools/app` is the adapter: JSON lines on stdio, and it follows
Claude transcripts itself. After a Claude Code update run its
`compare-sdk.mjs`, which checks the parser against the Agent SDK's.

Setup on a host: build `cargo build --release -p tmux2-app`, copy the binary to
`~/.local/bin`, and add the key the app shows under Hosts to `authorized_keys`.

The server needs the `servers_record` change in this branch, or a connected
phone makes `agents open` broadcast instead of opening locally.
