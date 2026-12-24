# OpenDive

Real-time Mac computer use with open components: a Skydive-like system you can run, read, and fork.

OpenDive is an early-stage open-source project from Phoenix Labs, which owns
and maintains it. It aspires to a Skydive-like experience: an agent that
operates your Mac live instead of in slow screenshot turns. OpenDive is
independent of OpenAI and is not affiliated with or endorsed by OpenAI or
Skydive. Skydive is OpenAI's real-time computer use feature in the ChatGPT
Mac app; OpenDive only measures itself against it.

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

> Status: research code. One acting loop works end to end on Calculator,
> Finder and YouTube in Safari, from typed goals. A first menu-bar app adds
> hold-to-talk voice; live video, the overlay and the safety gates are not
> built yet. Nothing here
> controls your Mac until you build it and grant Accessibility permission
> yourself.

```bash
git clone https://github.com/phnx-labs/OpenDive.git
cd OpenDive
swift build -c release --package-path daemon
export CEREBRAS_API_KEY=...   # your key; never commit it
python3 agent/odrun.py --app Calculator --task "What is 17 x 23?"
```

### Menu-bar app

```bash
./app/build.sh
open app/build/OpenDive.app --env CEREBRAS_API_KEY="$CEREBRAS_API_KEY"
```

Hold Command+Shift+Space, say what you want, and let go, or click the menu-bar
icon and say or type one request (right-click it for the menu). Tap the
shortcut once to listen all the time: a sentence that starts with "Dive" is a
request ("Dive, what is this page about?"). So is anything said in the 8
seconds after turning it on, after "Dive" said alone, or after OpenDive asks a
question; other speech in the room is ignored. Tap it again or press
Escape twice to stop. The app in front
is the one OpenDive acts on. An orb at the top right of the screen shows what
it heard, each command as it runs, and the time from letting go to done; it
pulses while it listens or works. Ask a question about what is on screen and
the answer appears next to the orb. Its stop button, or Escape twice, stops a
running request. Click the orb to type a request instead: the app in front
stays in front and is the one the request acts on. Return sends it, Escape
closes the field.

- Speech becomes text with Apple's recognizer, on device when the Mac
  supports it (the overlay says when it falls back to Apple's servers). The
  whole goal is sent once you let go; experiment 13 found that faster than
  acting on partial speech for everything but opening a result. If the
  microphone heard no speech for the last 0.26s before you let go and the
  transcript changed after your last sound, it already has every word and
  is sent at once; otherwise the app waits up to 1.2s for Apple's final
  transcript. The log records how long each took
  (`transcript ready N ms after letting go`).
- Touching the mouse or keyboard while a request runs stops it: odax refuses
  every further action and the overlay says "Stopped: you took over".
  OpenDive's own keystrokes do not count; they never pass through the
  hardware input system, and neither do modifier keys alone, so letting go
  of Command+Shift after talking is not a takeover.
- A step that sends, buys, publishes or approves something (a press on
  Send, Submit, Buy, Pay, Checkout, Post, Merge and similar, typing into a
  message or reply field with Return, or Command+Return) waits for you to click Confirm beside the orb.
  Only a click from the mouse counts: not your voice, not the model, not an
  Accessibility press from another agent. No click within 30s, the stop
  button or Escape twice means no. A program that already has Accessibility
  permission could still post a hardware-level click; nothing in user space
  prevents that. The check reads labels, so it is a heuristic: a send
  button with an unusual label, or a bare `key return` after `set`, gets
  through.
- odax never types into a password field (`AXSecureTextField`), with `set`,
  `type` or `key`.
- The app keeps one `odrun.py --serve` process and one odax per running app warm,
  so a request pays no process start or TLS setup.
- macOS asks for Accessibility, Microphone and Speech Recognition on first
  launch. The build is signed ad hoc, so a rebuild asks again, unless you
  set `SIGN_ID` to your own code-signing identity.
- The key comes from the environment the app is opened with; it is not
  stored anywhere. `open --env` puts it on that one command line, so it is
  briefly visible in the process list.
- Escape twice stops a request, but the app in front also receives those
  Escape presses.
- With the private `sessions` and `agents` CLIs installed, requests can also
  read and message your agent sessions; without them they only act on the
  app in front. Escape twice cannot recall a message or task already sent to
  an agent.
- Each step (what was heard, every command and result) is appended to
  `~/Library/Logs/OpenDive/opendive.log`, on this Mac only. Delete the file
  to clear it.

## Goal

OpenAI's Skydive (launched 2026-12-14, in the ChatGPT Mac app) replaced the
screenshot turn loop (screenshot → think → click → new screenshot) with a
persistent, full-duplex session: live desktop video and raw voice audio tokens
stream up to GPT-6.1 Terra, and actions, overlay drawings and speech stream
back down, at a claimed 17x (Default) to 26x (Fastest) lower see-to-click
latency than legacy computer use.

OpenDive asks how close open components can get.

## Models and techniques

### Works today

- **Model:** Thinking Machines Lab Inkling 2 Small (`inkling-2-small`) on
  Cerebras through its OpenAI-compatible API, at `reasoning_effort` low and
  temperature 0, over one kept-alive HTTPS connection. The reply streams,
  and each command line is executed the moment it is complete, so the
  first press lands while the model is still writing the rest of the plan
  (`agent/odrun.py`).
- **odax, a warm Swift Accessibility daemon** (`daemon/Sources/odax`): one
  process per app keeps the AX tree cached and updated from AX
  notifications. It answers `find`, `render` (a pruned, model-readable
  tree), `diff`, and with `--act` also `press`, `set`, `type` and
  `settle`. `--window TITLE` confines finds and presses to one window (keys
  from `type` still go to the app's key window); `--web` exposes web
  content in Safari, Chromium and Electron apps.
- **Semantic actions by label:** the model writes `press button "7"`,
  `set ROLE "LABEL" "TEXT"` or `type ROLE "LABEL" "TEXT" enter`, and odax
  resolves the label itself. `press` uses AXPress, else AXOpen, else
  select, on the element, its children or up to three ancestors, with no
  pointer movement and no focus change.
- **`type`:** for web fields that ignore a value set through AX (YouTube's
  search box), odax focuses the field and posts real keystrokes to that
  one app's process.
- **`key` and `open`:** `key cmd+t` posts one shortcut to the app's
  process; `open "https://..."` opens a web address with the app without
  activating it (a browser adds a tab). In Safari both run with another app
  in front ("start a new tab and go to YouTube": one call, about 0.5s). Arc
  brings itself to the front when it opens a URL, so `open` is not a
  background action there.
- **Expect check:** the model ends its plan with `expect "TEXT"`. After the
  app settles, the harness checks the tree locally; on a mismatch the model
  gets a correction turn with the updated tree (at most four turns in all).
  Benchmarks score each task by a regex on the final tree, not by the
  model's own `done`.
- **Head-to-head harness** (`agent/h2h.py`): one AX watcher is the
  stopwatch for every contestant, from goal given to expected text in the
  app's tree. Contestants: `odrun` (OpenDive), `computer` (computer-cli's
  `computer run`, Calculator and Finder only), `skydive` (the ChatGPT app,
  goal spoken with `say`) and `manual` (a person gives any agent the goal).
- **Input:** typed text (`--task` or a task file) on the command line; the
  menu-bar app adds speech (Apple's recognizer) and sends it to
  `odrun.py --serve`, which reads one JSON request per line on stdin and
  writes one JSON result per line.
- **Managing your agents** (`--fleet`, implied without `--app`, `agent/fleet.py`):
  before the first model call, OpenDive reads a live list of your agent
  sessions (running or idle ones and any that need you, one per title) and
  searches the last 14 days of sessions for the goal's keywords, about 0.3s
  in parallel. Both go into the prompt, so "what are my agents doing?" or
  "did the logo redesign finish?" is answered in one model call. The model
  can also call two API tools: `tell` (message an agent the goal names:
  typed into its terminal, else left in its mailbox) and `dispatch` (start a
  plan-mode agent on a machine registered as a worker, never your own
  computer). Inkling takes these actions through its tool channel; offered
  as text lines it planned them and wrote nothing (9 of 9 dispatch goals).
  Each runs at most once per goal. Its answer streams as `say` lines. With `--app` it can do
  both in one goal: Mac actions stay in the background.

  ```bash
  python3 agent/odrun.py --task "What are my agents doing? Anything that needs me?"
  python3 agent/odrun.py --app Calculator --fleet --task "Which agent is on the agent manager? Also work out 17 x 23 in Calculator."
  ```

- **MCP server for coding agents** (`agent/odmcp.py`): Claude Code, Codex
  or any MCP client can read an app's tree (`screen`), run one command
  (`act`) or hand OpenDive a whole goal (`run`, needs `CEREBRAS_API_KEY`).
  The same guards apply, and with no menu-bar app to click Confirm, steps
  that send or buy are refused. While you are using the mouse or keyboard
  (input in the last 1.5s), `act` and `run` refuse.

  ```bash
  claude mcp add opendive -- python3 /path/to/open-dive/agent/odmcp.py
  ```

### Planned or experimental

None of these works end to end yet.

- **Voice input:** the menu-bar app's hold-to-talk path is new and not yet
  timed against Skydive. Skydive's head start on long spoken goals comes from
  acting while the goal is still being spoken.
- **Planning from partial input:** `h2h.py --partial` feeds the spoken goal
  word by word at speech pace, as a simulated transcript, and plans while it
  arrives. It opens a video from YouTube results before the sentence ends,
  but is slower than the typed path everywhere else and fails the pause
  toggle (experiment 13). Opt in only; the default path waits for the
  whole goal.
- **Live screen video:** `odstream` is a dry-run sketch. It captures with
  ScreenCaptureKit (or a synthetic source) into hardware H.264 with no B
  frames, gates frames to a model cadence, and parses and fence-checks
  text commands, but never injects them. It has only been measured on the
  synthetic source; live capture needs Screen Recording permission.
- **Frame sampling:** `src/frame_sampler.py` is a stub; `next_frame()`
  always returns `None`.
- **Vision fallback** for apps without a usable AX tree: grounding from
  screenshots was measured in experiments 1 to 4 and 7, but no agent loop
  uses it.
- **Transport:** no WebRTC or WebSocket session; everything runs locally
  over a Unix socket and HTTPS calls.
- **Overlay window:** `odstream` parses overlay commands (`circle`, `line`,
  `label`), but nothing draws them.
- **Inkling 2 Mini and an action log:** not tested or built.

## Benchmarks

Full method, raw results and every caveat are in
[experiments/README.md](experiments/README.md) (experiments 1 to 13). In
short: on these tasks OpenDive's worst runs stay close to its median, it
missed one of nine Finder runs, and per-task results against Skydive are
mixed.

- **Calculator and Finder, OpenDive alone** (experiment 8, three runs per
  task): Calculator 18/18, total p50 0.71s, p90 0.98s, first press p50
  0.48s. Finder navigation in a scratch window 8/9, total p50 0.93s.
- **Against computer-cli** (experiment 9, six Calculator tasks): OpenDive
  18/18 at median 0.74s, `computer run` with Claude Sonnet 5.5 6/6 at
  median 5.45s, 3.6x to 15.7x slower per task. computer-cli had one run per
  task, so its column is not a median.
- **Against Skydive on Calculator** (experiment 11, idle Mac mini, three
  runs per task): both 18/18, p50 0.62s for OpenDive and 0.64s for Skydive.
  p90 is nearest rank (17th of 18): 0.76s and 7.06s, worst runs 0.88s and
  7.21s. On the two short goals OpenDive finishes in about 36 to 52
  percent of Skydive's time. On the long goals Skydive starts pressing
  keys before the sentence ends, finishes 0.22s and 0.26s sooner on two of
  them, and ties a third; on 2 to the 10th it took 7.06s against 0.62s.
- **YouTube in Safari** (experiment 12, four tasks, three runs each): both
  12/12, p50 0.97s for OpenDive and 1.33s for Skydive, but per task it is
  a split. OpenDive pauses a video far sooner (0.66s against 6.35s).
  Skydive opens a video from results within 0.26s of speech ending
  (OpenDive 1.00s) and goes home sooner (1.42s against 1.76s). Search is
  level.
- **Planning while the goal is spoken** (experiment 13, opt-in
  `--partial`, same Mac mini): the goal arrives word by word at speech pace
  plus an assumed 0.3s recognizer delay, and the clock starts when the last
  word is spoken, as Skydive's does. Opening a video finished before the
  sentence ended in 3 of 3 runs (Skydive 0.13s). Elsewhere it was slower:
  Calculator 18/18 at p50 1.33s against 0.58s typed and 0.64s for Skydive,
  YouTube 9/12 at p50 1.45s, with all three pause runs failing on the
  toggle. It makes several times as many model calls as a typed run
  (6 to 12 against 1 to 4 on YouTube).

Read these with the caveats:

- OpenDive gets typed text and pays no speech recognition. Skydive is
  given the goal by voice; its clock starts when speech ends, so its time
  includes its own speech recognition but not the speaking, and anything
  it does while still listening is free.
- Three runs per task, so small gaps are noise.
- The Calculator tasks are easy for OpenDive: clean labels, one plan per
  task. YouTube is the first real website, and there the results split.

```bash
python3 agent/odrun.py --bench agent/testdata/tasks.json --repeat 3
python3 agent/h2h.py --contestant odrun --only calc --repeat 3
python3 agent/h2h.py --contestant skydive --only calc-mul --say-device "BlackHole 2ch"
```

The Skydive contestant needs the ChatGPT app with Skydive set up, a Mac
idle for 60s, and an audio output Skydive's microphone hears.

## Honesty note: this is an approximation, not a clone

Inkling 2 Small is **text and image input, text output, no audio input**,
and no native continuous-video interface was disclosed at launch. Full
Inkling (975B total / 41B active) was pretrained on text, images, audio,
and video, but no live video inference interface is public, and it is a
multi-node deployment, not a laptop model.

Skydive's Terra, by contrast, natively consumes a live video feed and raw
audio tokens in one continuous session, with internal-activation safety
probes OpenAI built for real-time operation. OpenAI has not released that
model, harness, or code.

| Piece | Skydive | OpenDive today | OpenDive planned |
|---|---|---|---|
| Seeing | Continuous live desktop video | Pruned Accessibility tree from odax | Sampled frames, 2 to 5 fps, plus the AX tree |
| Hearing | Raw audio tokens, no STT step | Typed text, or Apple speech recognition in the menu-bar app | Separate fast STT, streamed in parallel |
| Acting | Continuous action and overlay stream | Semantic AX commands, streamed line by line | Plus overlay events over WebSocket |
| Model | GPT-6.1 Terra (closed) | Inkling 2 Small via Cerebras | Inkling 2 Small or Mini (Apache 2.0 weights), Cerebras or self-hosted |
| Safety | Two-stage internal-activation probes plus a reasoning monitor | Window scoping for finds and presses only; a research harness, not a sandbox | Action classifier, confirmation gates, action log |

## Target architecture

This is the design the project is building toward. Today only the
Accessibility path, odax actions and the model call exist; the frame
sampler, microphone, overlay, streaming transport and safety gate are
planned.

```
┌────────────────────────────────── your Mac ───────────────────────────────────┐
│                                                                              │
│  ScreenCaptureKit ──► frame sampler (2–5 fps, diff-aware) ──┐                │
│  Accessibility tree ──► element list (role, label, bounds) ─┤                │
│  Microphone ──► fast STT (streaming) ───────────────────────┤                │
│                                                             ▼                │
│                                                    ┌─────────────────┐       │
│                                                    │ streaming       │       │
│                                                    │ harness         │       │
│  HID / Accessibility actions ◄── action events ────│ WebRTC up:      │       │
│  Transparent overlay window  ◄── overlay events ───│  video + mic    │       │
│  (circles, arrows, notes)                          │ WebSocket down: │       │
│                                                    │  actions/overlay│       │
│  Stop: Esc x2 / Stop button / user mouse override   └────────┬────────┘       │
└──────────────────────────────────────────────────────────────┼───────────────┘
                                                               │
                                                               ▼
                                              ┌──────────────────────────────┐
                                              │ Brain                        │
                                              │ Inkling 2 Small / Mini       │
                                              │ via Cerebras (OpenAI-compat) │
                                              │ or self-hosted weights       │
                                              │                              │
                                              │ in:  frames + AX elements    │
                                              │      + transcript + goal     │
                                              │ out: command lines, e.g.     │
                                              │ press #REF, @FENCE click X,Y │
                                              └──────────────────────────────┘
                                                               │
                                              safety gate ─────┘
                                              (confirm send / delete / spend,
                                               action log, allowlist)
```

The original plan builds the Mac client on computer-cli
([`@phnx-labs/computer-cli`](https://www.npmjs.com/package/@phnx-labs/computer-cli)),
which owns ScreenCaptureKit frames, Accessibility access, HID input and an
app allowlist. So far OpenDive's own odax daemon covers Accessibility
access and actions, and computer-cli appears as a baseline contestant in
the benchmarks.

## Safety gates

Real-time control without turn breaks needs explicit gates. Three are built
(marked below); the allowlist, the action log and the exfiltration rule are
not. AX labels such as file names and page text go straight into the
prompt, so treat this as a research harness, not a sandbox.

1. **Human confirmation** before sending a message or email, permanently
   deleting files, spending money, granting permissions, signing in, or
   exposing secrets. The agent pauses and asks; it does not proceed on a timeout.
   *Built for sending, buying, publishing and approving:* `agent/odrun.py`
   matches the pressed label (or a message field submitted with Return)
   and waits for a hardware click on Confirm in the menu-bar app; a timeout
   is a no. Deleting and closing need the goal to ask for them; quit and
   close shortcuts are never sent. odax refuses password fields outright.
2. **Allowlist:** only apps the user explicitly allows. Everything else is
   invisible and cannot be acted on.
3. **Instant stop:** on-screen Stop, Esc twice within 1 second, and physical
   mouse or keyboard input overrides the agent immediately. *Built:* odrun
   sends `arm` to odax at the start of each request, and any hardware input
   after it makes every action fail with `err stopped`.
4. **Action log:** every proposed and executed action, with frame reference,
   timestamp, and confirmation state. Screen video and audio are not stored
   by default; transcripts and action logs stay local unless the user opts in.
5. **No silent exfiltration:** frames go only to the model endpoint the user
   configured (Cerebras, self-hosted, or other), never hardcoded.

## How we got here

Experiments 1 to 7 in [experiments/README.md](experiments/README.md)
shaped the design; [daemon/README.md](daemon/README.md) covers odax and
odstream in detail.

- **Screenshot grounding works but is slow** (experiments 1 to 4):
  Inkling 2 Small placed clicks inside the target element on full
  screenshots, at about 1 to 2s per call through Cerebras with large
  variance. Cropping and downscaling did not reliably get under 1s.
- **AX lookup is solved for structured apps** (experiment 5): `find` in
  the warm daemon was p95 0.071ms to 0.56ms across six apps, and p50
  0.093ms over the socket on Arc's 3022-node tree, where
  `computer describe` took 0.39s to 0.59s.
- **The streaming shell encodes fast** (experiment 6): p50 6.49ms per
  frame on the synthetic source, 0 B frames.
- **The model speaks the command syntax** (experiment 7): Inkling 2 Small
  answered `press #120`, the correct element, from the pruned AX render in
  0.295s server time. On a screenshot at low reasoning effort it hit the
  element center exactly in 1.135s, one call on one target.

The takeaway was that the model cannot be called once per click. It has
to plan several commands per call and stream them while the daemon
executes locally, which is what `agent/odrun.py` does.

## Roadmap

- [x] Grounding experiment: Inkling 2 Small, frame resolution and crop tradeoffs (experiments 1 to 4)
- [x] Warm AX daemon: cached tree, targeted query under 1ms, incremental diffs with a line budget (`daemon/`, `odax`)
- [x] Streaming shell sketch: ScreenCaptureKit, zero B frame H.264, frame fence, text command syntax, dry run (`odstream`)
- [x] Semantic press by AX ref or label, scoped to one window (`odax serve --act --window`)
- [x] Multi-command plans per model call, streamed and executed line by line (`agent/odrun.py`)
- [x] Keystrokes to one app's process for web fields, and web content via `--web` (`odax type`)
- [x] computer-cli and Skydive head to head on the same tasks and stopwatch (`agent/h2h.py`, experiments 9 to 12)
- [x] Manage agent sessions from the same loop: live session list and keyword search in the prompt, `tell`, `dispatch` (`agent/fleet.py`)
- [ ] Plan from partial input (streamed speech or keystrokes) to match Skydive acting mid-sentence: first try in experiment 13, wins only on goals that finish early
- [ ] Live capture (Screen Recording grant) and a real frame sampler, then WebRTC or WebSocket transport
- [ ] WebSocket action and overlay channel, plus the transparent overlay window
- [ ] Streaming STT voice path, mid-task steering
- [ ] Vision fallback in the acting loop for apps without a usable AX tree
- [ ] Inkling 2 Mini against Small
- [x] Safety gates: stop on the owner's mouse or keyboard, a hardware click to confirm sending or buying, no typing into password fields
- [x] MCP server for coding agents (`agent/odmcp.py`)
- [ ] Action log with confirmation state, and an app allowlist
- [ ] Cost per hour, and see-to-click latency once frames stream

## License

There is no LICENSE file yet; a license has not been chosen.

## Related

- computer-cli: [`@phnx-labs/computer-cli`](https://www.npmjs.com/package/@phnx-labs/computer-cli), Mac client and baseline contestant
- browser-cli: https://github.com/phnx-labs/browser-cli, signed-in browser control
- agi-cli / agents-cli: https://github.com/phnx-labs/agi-cli, agent fleet
- Inkling: Thinking Machines Lab, Apache 2.0 weights; Cerebras preview model `inkling-2-small`
