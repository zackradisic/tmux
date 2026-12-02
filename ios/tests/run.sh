#!/bin/bash
# Run the app's pure-Swift tests (no simulator): ios/tests/run.sh
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -swift-version 6 -o "$out/markdown" Tmux2/Model/Markdown.swift tests/main.swift
"$out/markdown"
# Agent identity is (node, id): Agent.swift and DaemonClient.swift on their own.
swiftc -swift-version 6 -o "$out/identity" Tmux2/Model/Agent.swift Tmux2/Model/SendQueue.swift Tmux2/Model/Questions.swift Tmux2/Net/DaemonClient.swift tests/identity/main.swift
"$out/identity"
# Media transfer: line splitting, off-main decode, the sparse cache (no network).
swiftc -swift-version 6 -o "$out/media" Tmux2/Model/Agent.swift Tmux2/Model/SendQueue.swift Tmux2/Model/Questions.swift Tmux2/Net/DaemonClient.swift Tmux2/Net/MediaStream.swift tests/media/main.swift
"$out/media"
# Media route chooser: direct to the file's node, else relayed (fake daemons).
swiftc -swift-version 6 -o "$out/route" Tmux2/Model/Agent.swift Tmux2/Model/SendQueue.swift Tmux2/Model/Questions.swift Tmux2/Net/DaemonClient.swift Tmux2/Net/MediaStream.swift Tmux2/Net/MediaRoute.swift tests/route/main.swift
"$out/route"
# The list's order as desktop z3 makes it, and its state.toml reader.
swiftc -swift-version 6 -o "$out/listorder" Tmux2/Model/Agent.swift Tmux2/Model/SendQueue.swift Tmux2/Model/Questions.swift Tmux2/Net/DaemonClient.swift Tmux2/Model/ListOrder.swift tests/listorder/main.swift
"$out/listorder"
# The new chat's harness picker: HarnessChoice.swift on its own.
swiftc -swift-version 6 -o "$out/harness" Tmux2/Model/HarnessChoice.swift tests/harness/main.swift
"$out/harness"
# Sending, queueing and steering as z3 does: SendQueue.swift on its own.
swiftc -swift-version 6 -o "$out/sendqueue" Tmux2/Model/SendQueue.swift tests/sendqueue/main.swift
"$out/sendqueue"
# User items the harness assembled (agent messages, task reports): Wrappers.swift on its own.
swiftc -swift-version 6 -o "$out/items" Tmux2/Model/Wrappers.swift Tmux2/Model/Questions.swift tests/items/main.swift
"$out/items"
# How a transcript folds: Folds.swift over Item.swift (and what Item needs).
swiftc -swift-version 6 -o "$out/folds" Tmux2/Model/Folds.swift Tmux2/Model/Item.swift Tmux2/Model/Wrappers.swift Tmux2/Model/Questions.swift Tmux2/Model/Markdown.swift tests/folds/main.swift
"$out/folds"
cargo test --release --quiet --manifest-path graphcore/Cargo.toml 2>&1 | grep -E "^test result|FAILED|panicked"
