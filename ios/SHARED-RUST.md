# Sharing Rust with the app (future plan, not started)

Decided Nov 1 2026: write this down and leave it. We have not explored the
app enough to know where the boundaries should go, so for now the app stays
plain SwiftUI and copies the few rules it needs (`Agent.group` is
`project_of` from `plugin-host/examples/agents/src/view.rs`).

## The problem

A plugin's provider runs on the server, and its view half decides how rows
are named, grouped and sorted. The phone cannot run that view half, so each
rule is written twice and they drift. The phone also cannot see what only
the view half reads, such as the manual project order (`pick_proj_order`).

Moving that logic into the provider is the wrong fix: new rules would need a
server update, and anything that is not already in a fetched row would be a
network round trip. Switching views has to stay instant.

## The idea

Compile Rust into the app and call it from SwiftUI, in-process. Native code
is fine on iOS; only runtime code (wasm with a JIT, downloaded plugins) is
blocked, so it ships with the app and a change needs a rebuild.

Two shapes, and we have not chosen:

1. **A pure crate.** Something like `agents-core`, with no SDK dependency:
   rows in, sections out. The wasm plugin and the app both import it. Swift
   keeps ssh, the keychain and the drawing. Candidates: project names, status
   bands, unread, grouping, sorting, the `listkit` query parser, markdown
   parsing.
2. **A second host.** Recreate the host functions behind an interface, with a
   SwiftUI implementation, so more of a plugin's view code runs unchanged on
   the phone. It shares more, but it fixes an API boundary before we know
   what the boundary should be, which is why it waits.

## What it costs

- `aarch64-apple-ios` and `aarch64-apple-ios-sim` targets, an xcframework, and
  an Xcode build step before Swift compiles. Probably UniFFI for the bindings.
- `Agent` lives in `store.rs`, which imports the SDK, and `listkit` depends on
  the SDK. The pure parts have to be moved out of both.

## When to come back to it

When a rule has been copied to Swift enough times to hurt, or when Slack needs
the same logic in both places. By then the app should show which parts are
really shared.
