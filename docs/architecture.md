# How Halcyon is built

```
 SwiftUI screens ── Monitor (pace, readings) ── Core.swift
                                                   │  one call: halcyon_call(method, json) -> json
                                                   ▼
 Rust core:  net ─ stats ─ diagnose ─ proof ─ channels/regdb ─ survey ─ stutter ─ change ─ store
```

**Why two languages.** Everything that decides something lives in Rust, where it can be tested without a
network, a window or a Mac radio. Swift holds what only macOS can do: the radio, permissions, drawing.
A panic in the core is caught at the boundary and comes back as an error.

## One reading

1. `Monitor` wakes: every 5 s with the window open, 30 s hidden, 60 s saving power, 120 s when hot, never
   asleep. macOS may shift each wake-up by 15% to group it with others.
2. The core sends pings without admin rights to two public addresses and to the router, plus two whose
   life is limited to one and two hops. A packet that dies at hop one makes the router answer even if it
   ignores pings.
3. `diagnose` names the weak leg. Traffic to the internet crosses the Wi-Fi first, so a router that looks
   worse than the path through it is only slow at answering pings, and is not blamed.
4. One averaged row a minute goes to SQLite.

## Safe changes

`change.rs` is a state machine over two traits, `Device` and `Journal`:
**record the old value, apply, read back, check the connection, then keep or undo.** The journal is
written before the device is touched, so a crash at any point can be finished or undone at next launch.
Tests run every fault at every crash point, 640 cases.

For DNS the undo does not depend on Halcyon at all: a small guard process puts the old servers back
unless it is told to keep the new ones.

Policy refuses changes that weaken security in exchange for speed.

## Proof

Old and new alternate (A B B A ...). Each pair gives one difference. The result is the median of pairwise
averages with an exact Wilcoxon signed-rank interval, compared with a threshold a person would notice.
Better, worse, no real difference, not sure.

## Drawing without cost

- The drifting water is three shape layers moved by the system compositor. The app does nothing per frame.
- The graph redraws when a reading arrives, not continuously.
- Motion stops when the window is hidden and when Reduce Motion is on.

## Adding a router

Implement `Device` for it: read a setting, write a setting, say which settings exist. Nothing is offered
on screen that the router did not report. Today only macOS DNS and the simulator implement it.

## Where things are

| Path | Holds |
|---|---|
| `core/src` | The decisions. `cargo test` |
| `core/tests/live.rs` | Checks against the real network. `cargo test -- --ignored` |
| `core/tests/versus.rs` | The DNS rule race |
| `mac/Sources` | The app, one file per screen |
| `mac/icon.swift` | Draws the icon at build time |
| `core/data/regdb.txt` | Channel rules per country |
