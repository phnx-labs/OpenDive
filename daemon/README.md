# daemon: warm AX daemon and streaming shell

Two Swift executables for the local side of OpenDive. `odax` acts only
when served with `--act`; `odstream` parses and measures only.

```bash
cd daemon
swift build -c release
```

Requires macOS 14 or later and Accessibility permission for the process
that runs `odax`. `odstream capture` without `--synthetic` also needs
Screen Recording permission.

## odax: warm Accessibility daemon

One persistent process per app keeps the Accessibility tree in memory,
so a targeted query never pays for a full tree dump.

- Cold walk once, batched: one `AXUIElementCopyMultipleAttributeValues`
  IPC per element (role, subrole, title, description, value, identifier,
  position, size, children, enabled).
- Label index for exact matches, substring scan as fallback, optional
  role filter.
- `find` returns the cached hit and makes one live AX round trip to
  confirm the element still exists and to read its current frame. A
  stale hit refreshes its parent subtree and retries once.
- An `AXObserver` on the app marks nodes dirty on value, title,
  created, destroyed, layout, row count, menu, and window notifications.
  Marks coalesce for 8 ms, then only the dirty subtrees are re-walked.
  Value and title changes re-read one element, not a subtree.
- Every refresh emits diff lines and bumps a revision:
  `+ 120 AXButton "Gmail" @5,83,50,47`, `- 120 AXButton "Gmail"`,
  `~ 155 AXStaticText "72.80 GB" value: "73.74 GB" -> "72.80 GB"`.
  `diff REV BUDGET` returns lines since a revision, capped by a line
  budget, the same idea as Skydive's AX difference line budget.
- `render BUDGET` is a pruned, model-readable tree: unlabeled
  structural containers are flattened and subtrees with no label are
  dropped.
- `--web` sets `AXManualAccessibility` so Chromium and Electron apps
  (Arc, Slack, VSCodium) expose their web content. This changes no
  visible state.

With `--act`, the daemon also takes `press TARGET`, `set TARGET "text"`,
`type TARGET "text" [enter]` and `settle MS`. `arm` starts a takeover
watch: after it, any mouse input or key press from the hardware makes every
action fail with `err stopped` until the next `arm` (keys odax posts and
modifier keys alone do not count); it replies with how long the hardware
has been idle. `set` and `type` refuse password fields
(`AXSecureTextField`), and `key` refuses while one has focus. TARGET is `#REF` or
`ROLE "LABEL"`; `ROLE ""` is the first unlabeled element of that role.
`press` does what a click would without a pointer: AXPress, else AXOpen,
else select, on the element, its children, then up to three ancestors.
`type` focuses the element and posts real keystrokes to that app's
process only, for web inputs that ignore a set AXValue (YouTube's search
box); `enter` presses Return after. `key SPEC` (e.g. `key cmd+t`) posts
one shortcut to that process, and `open "URL"` opens a URL with the app
without activating it (Arc activates itself anyway). `--window TITLE`
confines render, find and actions to one window. `agent/odrun.py` is the
model loop on top.

```bash
.build/release/odax bench Finder --n 300            # in-process timing report
.build/release/odax serve Calculator --act          # acting daemon
.build/release/odax q 'press button "7"'
.build/release/odax bench "Activity Monitor" --watch 8
.build/release/odax serve Arc --web                 # daemon on /tmp/odax.sock
.build/release/odax q 'find button "Gmail"'
.build/release/odax q 'diff 0 40'
.build/release/odax q 'render 120'
.build/release/odax qbench 'find button "Gmail"' --n 200
```

### Measured on the author's laptop, 2026-12-15

Apple Silicon. 300 targeted finds per app, cycling through up to
40 labeled interactive elements per app.

| App | Nodes | Cold full walk | find p50 | find p95 | find max | Hits |
|---|---|---|---|---|---|---|
| Finder | 896 | 92 to 156 ms | 0.05 ms | 0.56 ms | 3.3 ms | 300/300 |
| Activity Monitor | 63 | 5 to 31 ms | 0.03 ms | 0.13 ms | 0.30 ms | 300/300 |
| Calendar | 735 | 81 to 429 ms | 0.024 ms | 0.071 ms | 0.13 ms | 300/300 |
| Messages | 94 | 41 to 64 ms | 0.10 ms | 0.16 ms | 4.5 ms | 300/300 |
| Slack (`--web`) | 603 | 62 to 83 ms | 0.034 ms | 0.077 ms | 0.11 ms | 300/300 |
| Arc (`--web`) | 3022 | 180 to 260 ms | 0.047 ms | 0.087 ms | 0.12 ms | 300/300 |

Over the Unix socket from a separate client process, on Arc's 3022 node
tree, `find` round trip was p50 0.093 ms, p95 0.135 ms, max 0.33 ms
(200 queries). The same app through `computer describe --json` took
0.39 s, 0.44 s, and 0.59 s per call. `render 120` took 0.28 ms and the
full 280 line pruned render took 1.3 ms.

Incremental diffs:

- Activity Monitor, 8 s passive watch, no input sent: 28 notifications
  coalesced into 8 flushes and 28 diff lines. Notification to diff
  p50 10.2 ms, p95 12.3 ms, including the 8 ms coalescing window.
  Flush work p50 0.95 ms.
- Re-walking a small dirty subtree (2 to 7 nodes): 0.1 to 0.3 ms.
- Re-walking a whole window when nothing changed: 4.4 ms for 54 nodes,
  25 ms for Finder's 324, 33 ms for Slack's 590, 75 ms for Calendar's
  726, 167 ms for Arc's 2913. Notifications are scoped so a whole window
  re-walk is the rare path, but Arc's number says page navigations
  should be followed by a targeted refresh, not a window walk.

Targeted query plus live verify is under 1 ms at p95 on every app
tested, against a 50 ms target. AX lookup is no longer the bottleneck:
at 200 clicks per minute the per action budget is 300 ms, and finding
the element now uses about 0.03 percent of it.

Not measured yet: semantic press (`AXPress`) latency and click to AX
change verification, because nothing here performs actions yet.

## odstream: streaming session shell sketch

- ScreenCaptureKit display capture at a frame rate cap and a picture
  scale, NV12, change gated: idle frames from ScreenCaptureKit are
  skipped and dirty rect area is recorded.
- VideoToolbox H.264, hardware only, `RealTime`,
  `AllowFrameReordering=false` so there are no B frames,
  ConstrainedHigh profile, low latency rate control.
- Optional Annex B output (`--out`) to check with ffprobe.
- Frame fence: every changed frame gets a generation number, a picture
  size change starts a new layout epoch. Model cadence (`--model-fps`)
  samples the newest frame for the model while transport carries
  every changed frame.
- Text command syntax (`Sources/odstream/Commands.swift`), one line per
  command, parsed as each line streams in:
  `@FENCE click X,Y`, `move`, `drag`, `scroll`, `type "TEXT"`,
  `key CHORD`, `press #REF`, `press ROLE "LABEL"`, `confirm MS X,Y`,
  `confirm.cancel`, `circle`, `line`, `label X,Y : TEXT`, `clear`,
  `wait`, `stop`. Coordinate commands must carry a fence. A fence
  that is older than the layout epoch or older than 500 ms, from the
  future, or a point outside the picture is rejected before input.
  AX commands (`press #REF`) need no fence.
- Dry run only: accepted commands print what they would do.

```bash
.build/release/odstream capture --seconds 8 --fps 30 --scale 0.5 --out /tmp/s.h264 --commands testdata/commands.txt
.build/release/odstream capture --synthetic 1512x982 --seconds 8 --out /tmp/s.h264 --commands testdata/commands.txt
.build/release/odstream parse --picture 1512x982 < testdata/commands.txt
ffprobe -v error -show_entries frame=pict_type -of csv=p=0 /tmp/s.h264 | sort | uniq -c
```

### Measured on the author's laptop, 2026-12-15

Live capture was blocked: the SSH session and `term` sessions on that laptop
do not have Screen Recording permission, and ScreenCaptureKit returned
`-3801 The user declined TCCs`. Granting it needs a click in System
Settings on the laptop. The encoder, fence, and command path were measured
with `--synthetic 1512x982`, a gray frame with one moving 120x40 block
at 30 fps, which goes through the same `ingest` and encoder code.

- 241 frames in 8.0 s, 30.1 fps, 31 model cadence frames at 4 fps.
- Hardware H.264 encode, submit to encoded: p50 6.49 ms, p95 9.34 ms,
  max 38.4 ms (the first frame).
- ffprobe on the Annex B output: 2 I frames, 238 P frames, 0 B frames,
  `has_b_frames=0`, High profile family, 1512x982.
- Command replay against the live fence: 20 lines, 15 accepted, 4
  rejected (no fence, fence 1021 ms old, point outside picture, fence
  from the future), 1 parse error (unknown verb), 0 injected. Parse
  plus fence check took 6 to 113 microseconds per line.

Not built yet: network transport (WebRTC with a pre-negotiated
channel, or WebSocket), the overlay window, local preemption on user
mouse and keyboard input, and the input layer.
