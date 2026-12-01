# Building on homemac

The laptop overheats under Xcode, so builds and the simulator run on `homemac` (M5 Max) and only
the results come back. `remote.sh` ships this `ios/` folder with rsync, then runs `dev.sh` there.
`dev.sh` itself is unchanged and still builds locally.

```bash
ios/remote.sh sim                 # sync, build for the simulator on homemac, boot it, install, launch
ios/remote.sh shot list           # screenshot it -> /tmp/z3remote/list.png on the laptop
TMUX2_FAKE=1 TMUX2_QUIET=1 TMUX2_TEST_OPEN=000000000001 ios/remote.sh sim   # fake daemon, open an agent
ios/remote.sh mac                 # Mac app, build only (never launched there)
ios/remote.sh duo                 # iphoneos build there, signed + installed on the Duo from here
TMUX2_NO_INSTALL=1 ios/remote.sh duo   # ...stop after signing
ios/remote.sh fake | fake stop    # the fake agenthubd on homemac
ios/remote.sh down                # shut the homemac simulator down
```

## What runs where

| Step | Where |
|---|---|
| rsync of `ios/` (no `graphcore/target`, derived data, xcuserdata; `--delete` inside `ios/` only) | laptop -> `homemac:~/Code/tmux2-ios/ios` |
| `graphcore/build.sh`, `xcodebuild`, simulator, screenshots | homemac |
| fake daemon (`fake_agenthubd.py`, copied from `~/Code/agenthub/tools/fake-daemon`) | homemac, socket `/tmp/t2remote/fake.sock`, log `~/Code/tmux2-ios/remote/fake.log` |
| `codesign` (`remote-sign.sh`) and `devicectl` for the phone | laptop (the phone is paired only here) |

- Every `TMUX2_TEST_*` set on the laptop reaches the app as `SIMCTL_CHILD_TMUX2_TEST_*`.
  `TMUX2_FAKE=1` adds a fake agenthub host plus `TMUX2_TEST_DAEMON_SOCK` pointing at the fake.
- `TMUX2_SIM` picks the simulator (default `iPhone 17 Pro`; `iPad mini (A17 Pro)` exists, there is
  no foldable iPhone device type in Xcode 26.6). `TMUX2_REMOTE_SRC=<dir>` ships another `ios/`
  folder (a worktree or scratch copy). `TMUX2_REMOTE=<host>` changes the machine.
- homemac has no `timeout`; `remote.sh` puts a perl shim in `~/Code/tmux2-ios/remote/bin`.
  `sokol-shdc` was copied to `~/Code/sokol-tools-bin/bin/osx_arm64/` there (the fallback path in
  `graphcore/build.rs`). The Rust iOS targets were added with rustup.
- ssh calls share one connection (`ControlPath=/tmp/z3remote-ssh-*`, 2 min).

## Phone signing

homemac has no signing identity, so `duo` builds with `CODE_SIGNING_ALLOWED=NO` there and
`remote-sign.sh` signs on the laptop: debug dylibs first, then the app, with the laptop's
"Apple Development" identity, the `embedded.mobileprovision` from the last local device build
(`/tmp/z3ios/dddev/.../Tmux2.app`) and the entitlements that build was signed with. No key or
certificate leaves the laptop. When that profile expires, run `ios/dev.sh duo` once locally.
Proven Nov 18 2026: a homemac-built app installed and launched on the Duo this way.

## Timings (Nov 18 2026, end to end from the laptop)

| Target | clean derived data | one-line Swift edit | laptop today |
|---|---|---|---|
| sim | 27 s | 7 s (sync 2, build 4) + 2 s per shot | ~13 s build |
| mac | 21 s | 4 s | - |
| duo (to signed .app here) | 28 s | 6 s + install ~3 s | ~18 s build + 3 s install |

Laptop CPU during a remote build: no change from its idle load (rsync/ssh only).

## Known limits

- **homemac has Xcode 26.6 (iOS SDK 26.5); the laptop has 27.0.** The tree does not build there as
  is: Swift 6.3 cannot type-check `Tmux2/Views/Graph/GraphFakeAgents.swift:23` in time. The
  timings above used a scratch copy with that line split in two typed lets. Fix: Xcode 27 on
  homemac (below), or split that expression in the tree.
- Apps built there carry the iOS 26.5 SDK; anything behind `#available(iOS 27…)` or built against
  27-only API will not compile until homemac has Xcode 27.
- The homemac simulator is headless (no Simulator.app window); look at it through `shot`.

## Owner setup on homemac

1. Install Xcode 27.0 (same build as the laptop, 27A266a), open it once, accept the licence and
   install the iOS 27 platform + simulator runtime when it asks (Settings > Components).
2. Optional, to sign on homemac instead of the laptop: Xcode > Settings > Accounts, sign in, select
   team 469ZHHB7ZW, "Manage Certificates" > + Apple Development. Not needed for `remote.sh duo`.

## DO NOT install homemac phone builds while homemac has an older Xcode

`remote.sh duo` built with Xcode 26.6 (iOS 26.5 SDK) produces an app WITHOUT the foldable-iPhone
(Duo) layout: installed on the Duo on Nov 18 2026 it replaced the owner's working app and he lost
the unfolded layout until a laptop build (`ios/dev.sh`, Xcode 27.0, iphoneos27.0 SDK) was
reinstalled. Until `xcodebuild -version` on homemac matches the laptop's, use homemac only for
`sim`, `shot` and `mac`; phone installs come from `ios/dev.sh` on the laptop.
