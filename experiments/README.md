# Experiments

## 1. Click grounding (grounding.py)

Question: can Inkling 2 Small locate a named UI element in a desktop
screenshot, accurately enough to click it?

```bash
export CEREBRAS_API_KEY=...   # your key; never commit it
python3 experiments/grounding.py screenshot.png "the Send button"
```

Output is JSON: `{"found": true, "x": 0-1000, "y": 0-1000, "confidence": ..., "label": ...}`
with x/y normalized to the image. Score hit/miss by checking whether
(x, y) lands inside the element's real bounds, ideally from the
Accessibility tree via computer-cli, not by eyeballing alone.

Suggested first run:
- 10 screenshots (Finder, Safari/Arc, Mail, a code editor, System Settings)
- 3 element queries each (one obvious, one small icon, one absent element)
- Record: found correct / found wrong / correctly absent / hallucinated,
  plus latency per call and token usage from the API response.

That tells us whether sampled-frame grounding is viable before building
the streaming harness.

## Results

### Experiment 1: macOS menu bar (2026-12-15)

- Model: Thinking Machines Lab Inkling 2 Small (`thinkingmachines/inkling-2-small`)
- Provider: OpenRouter, with the API key from the environment
- Screenshot: whole display on the author's laptop, 1800x1169, frontmost app ChatGPT
- Target: the File menu in the top menu bar
- Predicted center: x=79, y=16 (normalized 0-1000), confidence 0.98
- Accessibility ground truth: bounds [122, 0, 42, 39], center x=79, y=17
- Error: about 1 normalized unit. Inside the element bounds.
- Latency: 5.3s total, including key loading and the API call
- Nothing was clicked. The screenshot was not committed.

### Experiment 2: small elements inside a web page (2026-12-15)

Harder test: a real web page in Arc on the author's laptop, the public GitHub
repo page for this project (now phnx-labs/OpenDive). No clicks, no login, no personal info
entered. Screenshot: whole display, 1800x1169, saved locally as
`experiments/screenshot-exp2.jpg` and not committed. Ground truth came
from `computer describe` Accessibility bounds for Arc. Model and
provider were the same as experiment 1.

Target A: the Star button near the top right of the GitHub repository
page, next to Fork and Watch.

- Predicted center: x=858, y=185, confidence 0.95
- Accessibility ground truth: bounds [1508, 201, 88, 28] pixels,
  center x=862, y=184 normalized
- Error: dx=-4, dy=+1, about 4 normalized units. Inside the bounds.
- Latency: 7.4s total, including key loading and the API call

Target B: the Wiki link in the GitHub repository navigation bar,
between Projects and Security.

- Predicted center: x=506, y=134, confidence 0.97
- Accessibility ground truth: bounds [865, 141, 70, 32] pixels,
  center x=500, y=134 normalized
- Error: dx=+6, dy=0, about 6 normalized units. Inside the bounds.
- Latency: 3.4s total, including key loading and the API call

Takeaway so far: sampled frame grounding with Inkling 2 Small is
accurate enough to land inside small in-page elements on these tests.
Latency is the open problem. A few seconds per frame is far from the
sub-second see-to-click loop this project is aiming at, so the next
work is latency: smaller crops, faster providers, and using the
Accessibility tree to avoid asking the model at all when the element
is already known.

### Experiment 3: Cerebras speed test, same targets (2026-12-15)

Same screenshot setup and same two targets as experiment 2, now via
Cerebras `inkling-2-small` with the API key from the environment.
Exactly two API calls were made, one per target, with no retries.
Screenshot: `experiments/screenshot-exp3.jpg`, 1800x1169, not committed.
Token counts were not returned by the grounding script, so cost per call
was not recorded.

Target A: the Star button in the repo header.

- Predicted center: x=858, y=183, confidence 0.95
- Accessibility ground truth: bounds [1508, 201, 88, 28] pixels,
  center x=862, y=184 normalized
- Error: dx=-4, dy=-1, about 4 normalized units. Inside the bounds.
- Latency: 1.722s API, 2.150s total including key loading
- OpenRouter comparison: 7.4s total in experiment 2, so about 3.4x
  faster end to end on this run
- Actions per minute upper bound: about 35 by API time, about 28 by
  total time, before click execution and verification

Target B: the Wiki link in the repo navigation bar.

- Predicted center: x=505, y=134, confidence 0.95
- Accessibility ground truth: bounds [865, 141, 70, 32] pixels,
  center x=500, y=134 normalized
- Error: dx=+5, dy=0, about 5 normalized units. Inside the bounds.
- Latency: 0.940s API, 1.390s total including key loading
- OpenRouter comparison: 3.4s total in experiment 2, so about 2.4x
  faster end to end on this run
- Actions per minute upper bound: about 64 by API time, about 43 by
  total time, before click execution and verification

Takeaway: Cerebras cut total latency from 3.4 to 7.4s down to 1.4 to
2.2s on the same targets, with similar grounding error. That is a real
improvement and still far from a sub-second see-to-click loop. Next
latency work is smaller crops, downscaled frames, and using the
Accessibility tree to skip the model call when the element is known.

### Experiment 4: AX-first and cropped grounding (2026-12-15)

Goal: get under 1s per grounding. The longer goal is 300 clicks per
minute, which is 200ms per action end to end. Code:
`experiments/fast_grounding.py`. Exactly four Cerebras API calls were
made in total, with no retries. Nothing was clicked.

Path 1, AX-first, no model call:

- One `computer describe --bundle company.thebrowser.Browser --json`
  call took 0.411s, 0.440s, and 0.472s across runs, with repeat
  timings of 0.40s, 0.44s, and 0.60s. It returned 513 elements,
  truncated, about 411KB of JSON. Parsing that JSON took about 1ms,
  so the cost is the CLI and daemon round trip and the full tree
  dump, not the search.
- Star and Wiki were not found in that tree on this run, because the
  front Arc tab was not the repo page at that moment. So AX-first
  would have missed and fallen back to the model here. When the
  element is in the tree, AX lookup alone is about 0.44s, an upper
  bound of about 136 actions per minute before click execution and
  verification. That is under 1s and still not 300 per minute.

Path 2, 400x200 crop around the known Accessibility bounds, sent to
Cerebras `inkling-2-small`, mapped back to full-screen coordinates.
Crop files were about 7.4KB and 7.8KB, versus 423KB for the full
screenshot. Screenshot: `experiments/screenshot-exp3.jpg`, not
committed.

Target A: the Star button in the repo header.

- Mapped predicted center: x=846.7, y=184.3, confidence 0.90
- Ground truth: x=862.2, y=183.9 normalized
- Error: dx=-15.5, dy=+0.4 normalized units. Still inside the
  element bounds in pixels.
- Latency: 0.034s crop prep, 1.378s API, 1.412s crop total,
  1.852s including the AX lookup. Full frame in experiment 3 was
  1.722s API and 2.150s total.
- Actions per minute upper bound: about 44 by API time, about 43 by
  crop total time.

Target B: the Wiki link in the repo navigation bar.

- Mapped predicted center: x=488.9, y=122.7, confidence 0.88
- Ground truth: x=500.0, y=134.3 normalized
- Error: dx=-11.1, dy=-11.6 normalized units. Still inside the
  element bounds in pixels, near the top edge.
- Latency: 0.012s crop prep, 1.861s API, 1.873s crop total,
  2.313s including the AX lookup. Full frame in experiment 3 was
  0.940s API and 1.390s total, so the crop was slower here.
- Actions per minute upper bound: about 32 by API time and by crop
  total time.

Path 3, same crop region downscaled to 200x100, about 3.1KB per
crop, two more API calls:

- Star: mapped x=805.8, y=168.0, error dx=-56.4, dy=-15.9. Outside
  the element bounds, a miss. Latency 5.952s API, 5.972s crop total,
  an outlier. About 10 actions per minute upper bound.
- Wiki: mapped x=473.3, y=143.2, error dx=-26.7, dy=+8.9. Outside
  the element bounds in x, a miss. Latency 0.979s API, 0.990s crop
  total, 1.462s including the AX lookup. About 61 actions per
  minute by API time, and it missed, so that speed does not count.

Takeaway: cropping did not reliably get under 1s. Native crop was
1.41s and 1.87s total with larger error than full frame, and
downscaling hurt accuracy and still produced a 6s outlier. Image
bytes dropped from 423KB to about 7.5KB without a matching latency
drop, so per-call model and network variance dominates at this size.
The only sub-second path measured here is AX-first at about 0.44s,
and only when the element is actually in the Accessibility tree.

On 300 clicks per minute: that needs 200ms per action including
seeing, deciding, clicking, and verifying. No path measured here is
close. AX describe alone is about 440ms. A cloud model call per step
is about 1 to 2s with large variance. Reaching 200ms would likely
need a persistent local session instead of per-step CLI and API
calls: a daemon that keeps the Accessibility tree warm and answers
targeted element queries in milliseconds, semantic press by element
reference instead of coordinate grounding, a local model for the
cases AX cannot resolve, pipelining so the next step is planned
while the current click executes, and verification from AX change
events instead of a fresh screenshot and model call. That is an
architecture change, not a faster crop.

### Experiment 5: warm AX daemon, targeted query (2026-12-15)

Goal: replace the 0.44s `computer describe` dump from experiment 4
with a persistent daemon that answers a targeted query in under 50ms.
Code: `daemon/Sources/odax`, details and the full table in
`daemon/README.md`. No model calls, nothing pressed or clicked.

- Targeted `find` (cached lookup plus one live AX verify of the hit),
  300 queries per app: p95 0.56ms Finder, 0.13ms Activity Monitor,
  0.071ms Calendar, 0.16ms Messages, 0.077ms Slack, 0.087ms Arc. Worst
  single query 4.5ms. 1800 of 1800 queries hit.
- Over the daemon's Unix socket from another process, Arc with 3022
  nodes: p50 0.093ms, p95 0.135ms. `computer describe` on the same app
  took 0.39s to 0.59s, so this is more than 4000x faster at p50.
- Cold full walk, paid once per attach: 5ms to 430ms depending on the
  app, 180ms to 260ms for Arc.
- Incremental diffs from AX notifications, Activity Monitor watched
  for 8s with no input: notification to diff p50 10.2ms including an
  8ms coalescing window, flush work p50 0.95ms. Diff lines look like
  `~ 155 AXStaticText "72.80 GB" value: "73.74 GB" -> "72.80 GB"`.

Takeaway: AX lookup is solved for structured apps. The 300ms per
action budget at 200 clicks per minute is now spent on deciding and
acting, not finding.

### Experiment 6: streaming shell, zero B frame H.264 (2026-12-15)

Code: `daemon/Sources/odstream`. ScreenCaptureKit capture into
VideoToolbox hardware H.264 with frame reordering off, a frame fence,
model cadence sampling, and the text command syntax parser.

- Live capture is blocked on the author's laptop over SSH: ScreenCaptureKit returned
  `-3801 The user declined TCCs`. A Screen Recording grant is needed.
- With the synthetic 1512x982 source at 30 fps: encode p50 6.49ms,
  p95 9.34ms. ffprobe: 2 I, 238 P, 0 B frames, `has_b_frames=0`.
- Command replay: 15 of 20 lines accepted, stale, future, off picture,
  and unfenced coordinate commands rejected, 6 to 113 microseconds
  per line, nothing injected.

### Experiment 7: does Inkling speak the command syntax? (2026-12-15)

Code: `experiments/command_syntax.py`. Question: can Inkling 2 Small
answer with one line of the odstream command syntax instead of JSON,
on the AX path and on the vision path? Three Cerebras calls were made
in the first run, no retries, plus one vision call in a second run,
four in total. The first call used a 24 token cap that hidden
reasoning consumed, so it returned no content and is not scored. The
script then made one call per path. Target: the Gmail button in Arc's
sidebar, AX ref 120, bounds 5,83,50,47.

AX path: the pruned `render 120` from odax (120 lines, 2677 prompt
tokens) plus the goal "Open Gmail."

- Reply: `press #120`. Correct element, valid syntax per
  `odstream parse`.
- Cerebras server time 0.295s: 0.066s prompt, 0.220s completion.
  Wall clock time was not captured because the log was truncated, and
  it was not re-run to save calls.
- 220 completion tokens, 212 of them reasoning, for a 4 token answer.

Vision path: Arc window screenshot downscaled to a 1200x710 picture,
130KB JPEG, 540 image tokens.

- Reply: `@FENCE click 60,199`. The model copied the placeholder
  instead of the frame number, so `odstream parse` rejected it.
- Truth center in picture pixels: 22,45. Error 38,154. Outside the
  element, a miss.
- 4.354s wall, 4.017s server, 4106 completion tokens, 4093 of them
  reasoning.

Vision path again, fourth and last call, `--vision-only
--reasoning-effort low`, same picture size and target, with the
prompt fixed to say FENCE must be replaced by the frame number given.
Results in `experiments/results-exp7-vision.json`.

- Reply: `@50 click 22,45`. Valid syntax, fence accepted.
- Truth center in picture pixels: 22,45. Error 0,0. Inside the
  element, a hit.
- 1.135s wall, 0.780s server (0.125s queue, 0.018s prompt, 0.635s
  completion). 529 completion tokens, 517 of them reasoning, down from
  4093 at default effort.
- About 53 actions per minute by wall time, inside the 30 to 60 per
  minute vision fallback target. This is one call on one target, so
  it shows the target is reachable, not that it holds across apps.

Takeaway: the AX path is the fast and correct one. One model call
that picks an AX ref is about 0.3s server time, and almost all of
that is hidden reasoning, not the answer. At 200 to 250 clicks per
minute the model cannot be called once per click. It has to plan
several commands per call, streamed line by line, while the daemon
executes and verifies locally. At default reasoning the vision path missed and
took 4.4s. With low reasoning effort and the fence instruction fixed,
it hit exactly in 1.1s, about 53 per minute. Results from a re-run are
written to `experiments/results-exp7.json`.

### Experiment 8: first acting loop, Calculator and Finder (2026-12-16)

Code: `agent/odrun.py`, `odax serve --act`. Question: can OpenDive finish
real tasks end to end, goal in, verified result out, at Skydive-like speed?
Results in `experiments/results-exp8.json`.

One model call per turn. Inkling 2 Small on Cerebras, `reasoning_effort`
low, gets the pruned AX render and the goal, and streams command lines.
Each line runs through the warm daemon the moment it arrives, so the
first press lands while the model is still writing the rest of the plan.
Presses are semantic (AXPress, else AXOpen, else select), so the pointer
never moves and the app is never brought to the front. Every task is
scored by a regex on the final AX tree, not by the model's own `done`.

Tasks: `agent/testdata/tasks.json`, six Calculator tasks and three Finder
navigation tasks in a scratch folder, three reps each.

| Run | Pass | Total p50 | Total p90 | First action p50 |
|---|---|---|---|---|
| Calculator, baseline (`press #REF`) | 12/18 | 0.82s | 1.99s | 0.57s |
| Calculator, labels plus `expect` | 18/18 | 0.71s | 0.98s | 0.48s |
| Finder, baseline | 5/9 | 5.18s | 23.0s | 1.65s |
| Finder, final | 8/9 | 0.93s | 5.80s | 0.59s |

What moved the numbers:

- Ref arithmetic was the Calculator failure. The model mixed up ref
  numbers and digit labels (`#21` for the button labeled 2). Targeting
  `press button "7"` through odax `find` fixed every case.
- The model never checked itself: it typed 3.75+4.5×2 and Calculator's
  precedence gave 12.75. The model now ends with `expect "TEXT"`, the
  harness checks the tree locally after settle, and only a mismatch costs
  a second call.
- In Finder the action is rarely on the labeled element: a folder icon
  is an `AXGroup` with no actions whose `AXImage` child opens, and a
  sidebar label is a static text inside an `AXCell` that opens. Activate
  now tries the element, its children, then three ancestors.
- Errors were invisible to the model, so it repeated a failing press
  three times. Command results now go back on every follow-up turn.
- Finder answers AXOpen with `cannotComplete` (-25205) and then opens.
  That result now reads as sent.
- Scope: Finder has the user's windows too, and an unscoped `find` once
  matched a path bar item in the user's own Downloads window (it re-opened
  the same folder, no visible change). `odax serve --window TITLE` now
  confines render, find and actions to one window.
- One kept-alive HTTPS connection to Cerebras, drained after an early
  `done` so it stays reusable.

Network caveat: during part of the session the laptop's network was degraded
(TLS to api.cerebras.ai took 10.4s, google.com connect 1.3s), while
Cerebras reported 0.04s to 0.4s server time per call. The Finder run with
the children fix (9/9, p50 3.23s) was taken then and is kept in the
results file but not in the table. Timings above come from healthy
network periods.

Skydive head to head: `agent/h2h.py` times every contestant with the same
AX watcher (it presses only to reset a task's starting state, before the
clock starts), from goal submit to the expected text appearing. The
Skydive driver posts its launcher hotkey (Option+Shift+Space), checks that
Skydive has keyboard focus, then types the goal and presses Return.
It refuses to start unless the Mac has been idle for 60s, and has no
mid-run abort of its own: Skydive's stop (Esc twice, or moving the mouse)
interrupts it. One attempt on `calc-mul` timed out at 120s with no change
in Calculator: Skydive was showing a macOS prompt, "Allow Skydive to find
devices on local networks?", which needs a person to answer and was left
unanswered. No Skydive number yet. `computer run` (computer-cli's own
loop) is wired as a third contestant but Calculator and Finder are not
on its app allowlist yet.

Limits worth knowing: AXOpen can open a new window outside the `--window`
scope (Finder opening a file), and if the scoped window disappears the
daemon fails closed, rendering "scope window is gone" and matching
nothing. AX labels such as file names and page text go straight into the
prompt, so a hostile label could steer presses inside the scoped window.
This is a research harness, not a sandbox.

### Experiment 9: head to head on the same Mac and stopwatch (2026-12-17)

`agent/h2h.py`, six Calculator tasks. Every contestant was timed by the same
odax watcher, from goal submit until the expected result appears in
Calculator's AX tree. Results in `experiments/results-exp9.json`.

| Task | computer-cli `computer run` (Claude Sonnet 5.5), 1 rep | OpenDive odrun (Inkling 2 Small on Cerebras), median of 3 | Ratio |
|---|---|---|---|
| 17 x 23 | 5.31s | 0.48s | 11.1x |
| 12345 x 6789 | 5.60s | 0.68s | 8.2x |
| (125 + 375) / 4 | 2.68s | 0.75s | 3.6x |
| (3.75 + 4.5) x 2 | 6.11s | 0.78s | 7.8x |
| 100 - 250 | 4.72s | 0.51s | 9.2x |
| 2^10, keypad only | 14.27s | 0.91s | 15.7x |
| All | 6/6, median 5.45s | 18/18, median 0.74s | |

First visible change: median 4.87s for computer-cli, 0.50s for OpenDive.
computer-cli drove Calculator with `key`, `type-text` and `click` calls
sent to its process (from `computer sessions`). OpenDive pressed AX
elements from one streamed plan, one model call in 17 of 18 runs. The
`exit: -9` on computer records is h2h stopping `computer run` once the
expected result appeared; the clock had already stopped. computer-cli
had one run per task, so its column is not a median.

Skydive: no number. It cannot be started by synthetic input on this
Mac. Its launcher is set to voice (`skydive.launcherInput = voice`),
Option+Shift+Space posted as a CGEvent, with or without separate modifier
key-down events, produced no launcher window and no change of keyboard
focus, and walking Skydive's AX tree crashes both odax and the
computer-cli helper. `h2h.py --contestant manual` covers this: a person
gives Skydive the goal by voice or text, and the clock starts at their
last keyboard or mouse input before Calculator first changes (or at the
first change for a spoken goal, which flatters Skydive). Skydive moving
the pointer before its first click also counts as input, which can only
shorten its measured time.

### Experiment 10: Skydive by voice (2026-12-17)

Skydive is voice first, so `h2h.py --contestant skydive` now drives it the
way a person does: press ChatGPT's "Open Skydive" button through AX to
start a live session, wait 2s, speak the task's `spoken` goal with `say`
through the Mac's speakers so Skydive's microphone hears it, then press
"Stop Skydive" until the button reads "Open Skydive" again. The clock
starts when the speech ends, so anything Skydive does while still
listening is free. The hotkey driver and `odax focus` and `odax windows`
are removed: posted hotkeys never opened anything.
Results in `experiments/results-exp10.json`.

| 17 x 23 | Skydive, voice | OpenDive | computer-cli |
|---|---|---|---|
| Goal given to 391 shown | 3.67s (1 run) | 0.48s (median of 3) | 5.31s (1 run) |
| First visible change | 0.98s | 0.35s | 5.11s |

That is one passing Skydive run. The rest of the attempts did not produce
a number, and each failure is recorded:

- Speech played into wired headphones, the default output, so Skydive's
  mic (the built-in microphone) never heard it. Two runs, no change in 90s.
- `say -a` with a device name aborts inside `say`; the numeric device
  id works, so the driver resolves the name through `say -a ?`.
- A run over the six Calculator tasks got through three before stopping.
  17 x 23 changed the tree at once but never showed 391, 12345 x 6789
  changed nothing, and the third could not find "Open Skydive"
  (`err no such element`). Afterwards ChatGPT still showed "Stop
  Skydive", so a Stop press had most likely been swallowed and the
  session was still live; it took two more presses to stop. The driver now
  confirms the stop, retries, and also stops on a failed start. The author
  also saw ChatGPT's window move during that session (not in the log),
  and stopped unattended Skydive runs there.

Read it as: on the one task Skydive completed, OpenDive finished in about
an eighth of the time, while Skydive got its listening time for free.
That is n=1 for Skydive. A fair Skydive number needs supervised runs, a
person present and either speaking or watching, across all six tasks.

Guarded batch, 2026-12-17 01:03 to 01:15 UTC: each task run alone, only
after two idle minutes, with a confirmed stop after each.

| Task | Skydive, voice, from end of speech | OpenDive, median of 3 | computer-cli |
|---|---|---|---|
| 17 x 23 (earlier run) | 3.67s | 0.48s | 5.31s |
| 12345 x 6789 | 2.58s (first change 1.88s) | 0.68s | 5.60s |
| (125 + 375) / 4 | 0.23s (first change 0.001s) | 0.75s | 2.68s |

The (125 + 375) / 4 number is not Skydive being faster. The spoken goal
was a long sentence, Skydive started pressing keys while it was still
being spoken, and the clock only starts when speech ends. It shows the
streaming advantage of a voice session, not see-to-click speed. 17 x 23
could not start a session in this batch, and Calculator had quit before
the last three tasks, so they did not run. Skydive's main app had also
exited by then.

So Skydive completed three Calculator tasks in total. Where its time is
comparable (17 x 23, 12345 x 6789), OpenDive finished in about 13 to 26
percent of Skydive's time.

### Experiment 11: full Skydive head to head on a quiet Mac (2026-12-17)

Same harness and stopwatch as experiments 9 and 10, run on a Mac mini
(macOS 27.3, nobody at it) instead of the author's laptop. The spoken goal
goes from `say` into the BlackHole 2ch virtual device, which is also
Skydive's microphone, so there is no speaker-to-mic path and no room noise.
Skydive's clock starts when speech ends; OpenDive's clock starts when the
goal text is submitted. Both stop when the answer shows in Calculator's AX
tree. Six Calculator tasks, three runs each, raw output in
`results-exp11-skydive.json`, `results-exp11-odrun.json` and
`run-exp11.log`.

Two task fixes came first. macOS 27's Calculator shows its number in the
`StandardInputView;value:...` label and calls its clear key "Clear" until
the display is empty, so the checks now accept both layouts. And the paren
task's old answer, 125, was also its first typed operand, so typing it
passed; the task is now (125 + 375) / 8 = 62.5. Experiment 10's 0.23s on
the old paren task was most likely that false pass.

| Task | OpenDive, median of 3 | Skydive, median of 3, from end of speech | Skydive acted before speech ended | Spoken goal length |
|---|---|---|---|---|
| 17 x 23 | 0.42s | 1.17s | 0 of 3 | 3.6s |
| 12345 x 6789 | 0.72s | 0.50s | 3 of 3 | 6.2s |
| (125 + 375) / 8 | 0.58s | 0.57s | 3 of 3 | 6.3s |
| (3.75 + 4.5) x 2 | 0.76s | 0.50s | 3 of 3 | 6.0s |
| 100 - 250 | 0.52s | 1.00s | 0 of 3 | 3.7s |
| 2 to the 10th, keypad only | 0.62s | 7.06s | 3 of 3 | 4.8s |
| All 18 runs | 18/18, p50 0.62s, p90 0.76s, max 0.88s | 18/18, p50 0.64s, p90 7.06s, max 7.21s | | |

p90 is nearest rank (17th of 18). "Acted before speech ended" is inferred
from a first AX change 0.001s to 0.003s after speech ended. The macOS 27
layout is the only one run here; the checks still accept the older
Calculator's layout, but that was not re-run.

Read it as:

- On a clean audio path Skydive is far faster than on the laptop
  (experiment 10 had 2.6s to 3.7s). Both systems now pass every run.
- On the two short goals, where Skydive waits for the sentence to end
  before acting, OpenDive finishes in about 36 to 52 percent of
  Skydive's time.
- On the long goals Skydive starts pressing keys while the goal is still
  being spoken, so most of its work is done before its clock starts.
  It finishes 0.22s and 0.26s sooner on 12345 x 6789 and the decimal
  task, ties on the paren task, and loses badly on 2 to the 10th.
- The clocks are not symmetric: OpenDive gets typed text and pays no
  speech recognition; Skydive's time includes its own recognition, but
  not the 3.6s to 6.3s of speaking.
- 2 to the 10th is ten keypad steps; Skydive took 5.3s to 7.2s, OpenDive
  0.6s in one model call.
- Overall medians are level (0.62s against 0.64s); OpenDive's worst run
  is 0.88s, Skydive's is 7.21s.

So per-task speed is at parity or better, and OpenDive is far more
consistent. Skydive's remaining edge is streaming: it acts on the goal as
it arrives. Matching that means OpenDive planning from partial input
(streamed speech or keystrokes) instead of waiting for the full goal.

### Experiment 12: YouTube in Safari, OpenDive against Skydive (2026-12-17)

The Calculator tasks are easy for OpenDive: clean labels, one plan per
task. This one is a real website. Same Mac mini, harness and voice setup
as experiment 11; Safari, not signed in to YouTube, so the homepage has no
recommendations and the tasks start from search. Four tasks, three runs
each, raw output in `results-exp12-odrun.json`,
`results-exp12-skydive.json` and `run-exp12.log`.

The harness changed from experiment 11: OpenDive now passes on the first
moment the expected text shows, even mid-run, and its watcher shares the
daemon with the agent. Its Calculator numbers are not directly comparable
with experiment 11. For OpenDive, `first_action_s` is the first command
sent; `first_change_s` (both contestants) is the first tree change.

Every run starts from the same page: the harness loads a blank page, then
the task URL, in Safari's current tab, and waits for a ready element.
Both contestants are timed by the same watcher, which polls the AX tree
from the moment the goal is given; for OpenDive it runs alongside the
agent, so neither the model's extra checking turns nor a page still
loading after `done` is miscounted.

What OpenDive needed first:

- `type`: YouTube ignores a search box value set through AX, so odax now
  focuses the element and posts real keystrokes to Safari's process only.
- `ROLE ""`: the search box has no label; the model wrote
  `type comboBox "" "lofi hip hop" enter`, which now resolves to the
  first unlabeled combo box.
- `text field "..."`: the model sometimes writes a role with a space; the
  parser joins it instead of dropping the line.

| Task | OpenDive, median (runs) | Skydive, median from end of speech (runs) | Spoken goal |
|---|---|---|---|
| Search YouTube for lofi hip hop | 0.87s (0.71, 0.87, 0.94) | 0.93s (0.82, 0.93, 1.53) | 3.1s |
| Open one of the videos in the results | 1.00s (0.99, 1.00, 1.45) | 0.13s (0.00, 0.13, 0.26) | 4.1s |
| Pause the video | 0.66s (0.60, 0.66, 0.69) | 6.35s (3.21, 6.35, 6.85) | 2.5s |
| Go to the YouTube home page | 1.76s (1.01, 1.76, 2.73) | 1.42s (1.25, 1.42, 2.00) | 2.8s |
| All 12 runs | 12/12, p50 0.97s, max 2.73s | 12/12, p50 1.33s, max 6.85s | |

Read it as:

- Both pass every run. Pooled medians favour OpenDive (0.97s against
  1.33s), mostly because of the pause task; per task it is split. Three
  runs per task, so small gaps are noise.
- Opening a video: Skydive finished within 0.26s of speech ending, once
  already done when it ended (0.00s is a floor), so it was acting during
  the sentence. OpenDive waits for the whole goal, then about 0.6s goes
  to its first command and about 0.3s more to the page.
- Pausing: Skydive took 3.2s to 6.9s after speech ended; OpenDive
  presses "Pause (k)" in one call, about 0.66s.
- Going home: Skydive was quicker (1.42s against 1.76s, about 20 percent),
  with page loads making up much of both. In debug runs before the batch,
  OpenDive typed `youtube.com` into Safari's address field or pressed the
  YouTube logo; the batch JSON does not keep command logs.
- Search is level (0.87s against 0.93s). Skydive heard "lo-fi hip hop"
  and searched that, so the check accepts both spellings.
- The clocks still differ: OpenDive gets typed text, Skydive's time
  includes speech recognition but not the 2.5s to 4.1s of speaking.
  "First change" is not meaningful here, since a playing video's time
  display changes the tree on its own.
- On yt-open, all three OpenDive runs ended at `max_turns` although the
  video was already showing; most likely its `expect` text did not match
  the page exactly. That costs model calls, not time to result.

### Experiment 13: planning while the goal is still being spoken (2026-12-19)

Skydive's one clear edge in experiments 11 and 12 is that it starts acting
before the user finishes speaking. This experiment gives OpenDive the same
chance: `agent/h2h.py --contestant odrun --partial`. Raw output in
`results-exp13-partial-calc.json`, `results-exp13-partial-yt.json`,
`results-exp13-typed-calc.json`, `results-exp13-typed-yt.json` and
`run-exp13.log` (lines cut at 200 characters; the JSON files are complete).

How it works (`GoalFeed`, `listen` and `act` in `agent/odrun.py`):

- The task's `spoken` sentence, the one Skydive hears, arrives one word at a
  time. Each word arrives when `say` would finish speaking it (every prefix
  of the sentence is timed with `say -o` and `afinfo`), plus 0.3s standing in
  for a streaming speech recognizer. There is still no microphone or speech
  recognition; this is a simulated transcript, and 0.3s is an assumption,
  not a measurement.
- While words arrive, one model call at a time sees the newest words, the
  current tree and the commands already run. It runs the steps the words
  already call for that are easy to undo, and ends with `wait`. It must not
  finish a number or search text that later words could extend, or submit,
  send, delete, buy or confirm anything.
- When the last word arrives, a call still streaming is cut off at its next
  streamed line (on its own connection, so the main one stays warm), and a
  normal full-goal call plans the rest from the current state, with the
  `expect` check as before.
- The partial prompt puts the tree first. In traced development runs
  (usage is not kept in the result files) Cerebras served 4,096 to 5,120
  of about 4,900 to 5,100 prompt tokens from cache on repeat calls while a
  YouTube goal was spoken, and those calls took 0.2s to 0.45s
  (`docs/exp13-trace.png`).
- The clock starts when the last word is spoken, as Skydive's does. A result
  that shows before then counts as 0. `first_action_s` and
  `first_change_s` are negative when they happened before speech ended;
  in these batches the first run of each task took its starting tree before
  the sentence was timed with `say`, so its `first_change_s` is not
  meaningful.

All runs on the Mac mini used in experiments 11 and 12, same day, typed
runs with the unchanged default path for reference. Skydive columns are
experiments 11 and 12, not re-run.

| Task | Spoken | Streamed goal, median (runs) | Typed goal, median | Skydive, median |
|---|---|---|---|---|
| 17 x 23 | 3.6s | 0.86s (2.22, 0.86, 0.80) | 0.42s | 1.17s |
| 12345 x 6789 | 6.2s | 0.86s (0.86, 0.85, 0.94) | 0.60s | 0.50s |
| (125 + 375) / 8 | 6.3s | 1.52s (0.93, 1.63, 1.52) | 0.58s | 0.57s |
| (3.75 + 4.5) x 2 | 6.0s | 2.07s (4.04, 2.07, 1.58) | 0.74s | 0.50s |
| 100 - 250 | 3.7s | 1.24s (1.36, 1.24, 1.22) | 0.53s | 1.00s |
| 2 to the 10th | 4.8s | 1.50s (1.29, 1.56, 1.50) | 0.65s | 7.06s |
| Calculator, 18 runs | | 18/18, p50 1.33s | 18/18, p50 0.58s | 18/18, p50 0.64s |
| Search for lofi hip hop | 3.1s | 1.45s (2.05, 1.45, 1.35) | 0.80s | 0.93s |
| Open a video from results | 4.1s | **0.00s** (0.00, 0.00, 0.00) | 1.03s | 0.13s |
| Pause the video | 2.5s | 0/3 passed | 3.76s (0.78, 11.63, 3.76) | 6.35s |
| Go to the home page | 2.8s | 2.28s (2.28, 2.00, 2.96) | 1.27s | 1.42s |
| YouTube, 12 runs | | 9/12, p50 1.45s | 12/12, p50 1.04s | 12/12, p50 1.33s |

Read it as:

- It works where a goal can be finished from its first words. "Open one of
  the videos" was done before the sentence ended in all three runs, ahead of
  Skydive (0.13s) and of typed OpenDive (1.03s). In one of them the agent
  never confirmed its `expect` and ran to `max_turns`, costing calls after
  the result was already showing, as in experiment 12. The YouTube p50
  covers the 9 passing runs, three of them these 0s.
- Everywhere else it is slower than the typed path, and on Calculator
  slower than Skydive. Whatever is left after the last word costs the 0.3s
  recognizer allowance plus one full-goal call, and early presses often make
  that call slower, not faster: 3.75 + 4.5 x 2 needed up to 11 calls when
  the final plan disagreed with the early one.
- Pausing failed every run. Pause is a toggle. The early press worked, but
  the YouTube player hides its controls, odax's tree kept showing
  "Pause (k)" or nothing, and later calls pressed it again. A step that is
  easy to undo is not safe to repeat. The typed path has the same weakness
  more mildly (one 11.6s run).
- The cost is real: a streamed YouTube run made 6 to 12 calls (`turns` in
  the results) of about 5,000 prompt tokens each in traced runs, against 1
  to 4 for typed. Back-to-back runs hit Cerebras's limit of 150,000
  tokens per minute, so these batches ran with `--gap 30` (YouTube) and
  `--gap 5` (Calculator) between runs.
- An earlier prompt that allowed only steps certain under any ending did
  better on Calculator (all six tasks under 1.3s median, 2 to the 10th
  finished before speech ended) but never acted early on "open one of the
  videos". Its raw files were overwritten, so treat that as a lead, not a
  result.

Takeaway: planning from partial input is the right shape, but with one
request per word on a request-response API it pays for itself only on
goals that can finish early. What would close the gap: a session that keeps
the conversation (and its cache) alive instead of fresh calls, a final call
that only confirms the early plan rather than re-planning, and an AX check
after any toggle before it can be pressed again. The default path is
unchanged; `--partial` is opt-in.

One unexplained failure: during development, odax's daemon exited once
mid-batch (`ConnectionRefusedError` on its socket) with no crash report. It
did not recur in the batches above, which logged odax's stderr to a file.
