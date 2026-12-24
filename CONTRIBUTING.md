# Contributing to OpenDive

OpenDive is early-stage research code maintained by Phoenix Labs.
Contributions are welcome, from a new benchmark task to a missing piece of
the roadmap. This guide covers setup, good first contributions, how to
propose changes, and how to run the benchmarks.

## Setup

You need a Mac. Everything that acts runs locally against the macOS
Accessibility API.

- **macOS 14 or later** (the Swift package's minimum, `daemon/Package.swift`).
  The Calculator tasks accept both the macOS 27 Calculator layout and the
  older one, but only the macOS 27 layout was re-run in experiment 11.
- **Swift 5.10 or later** (Xcode or the command line tools). Build both
  daemons from the repo root:

  ```bash
  swift build -c release --package-path daemon
  ```

  This produces `daemon/.build/release/odax` and
  `daemon/.build/release/odstream`. `agent/odrun.py` expects odax at that
  path.
- **Python 3.10 or later.** `agent/odrun.py` and `agent/h2h.py` use only
  the standard library; there is no requirements file.
  `experiments/visualize.py` needs Pillow.
- **Accessibility permission** for the app that runs odax, usually your
  terminal: System Settings, Privacy & Security, Accessibility. Without it
  odax exits with "Accessibility permission is not granted to this
  process". `odstream capture` without `--synthetic` also needs Screen
  Recording permission.
- **A Cerebras API key** in `CEREBRAS_API_KEY`. `agent/odrun.py` reads it
  from the environment and sends it as a bearer token; set
  `CEREBRAS_BASE_URL` to use another OpenAI-compatible endpoint. If the key
  is missing, the script's error message suggests the maintainers' own
  secrets wrapper; a plain `export` works just as well. Never commit a key
  (`.env` and `*.key` are ignored).

```bash
export CEREBRAS_API_KEY=...
python3 agent/odrun.py --app Calculator --task "What is 17 x 23?"
```

Calculator must be running. odrun prints each command with its time and
result, then a JSON summary.

Checks that need no model, no live sessions and no permissions (tool calls,
once-per-goal, agent naming, blocked shortcuts):

```bash
python3 -m unittest agent/test_fleet.py agent/test_guards.py
```

`agent/test_guards.py` covers the confirm gate and the MCP server's
protocol.

## Where to start

The [roadmap](README.md#roadmap) and the "Planned or experimental" list in
the [README](README.md#planned-or-experimental) are the source of truth.
Good first contributions:

- **New benchmark tasks** in `agent/testdata/tasks.json`, especially in
  apps beyond Calculator, Finder and Safari. More real websites would test
  the claim that matters most, since the Calculator tasks are easy
  (experiment 12).
- **Fix a known gap from [experiments/README.md](experiments/README.md).**
  For example, on `yt-open` every OpenDive run ended at `max_turns` even
  though the video was already showing, most likely because the model's
  `expect` text did not match the page exactly (experiment 12).
- **Planning from partial input:** act on a goal while it is still
  arriving, spoken or typed. This is Skydive's remaining edge on long goals
  (experiments 11 and 12).
- **odstream transport:** odstream captures, encodes and parses commands
  as a dry run; it has no WebRTC or WebSocket session and injects nothing.
- **The overlay window:** odstream already parses `circle`, `line` and
  `label` commands, but nothing draws them.
- **Frame sampler:** `src/frame_sampler.py` is a stub whose `next_frame()`
  always returns `None`.

### Task file fields

Each entry in `agent/testdata/tasks.json` is one task. Both
`agent/odrun.py --bench` and `agent/h2h.py` read the same file.

| Field | Required | What it does |
|---|---|---|
| `id` | yes | Short name. `--only` filters tasks by a regex on it. |
| `app` | yes | App name or bundle ID that odax attaches to. The app must already be running. |
| `goal` | yes | Typed goal given to OpenDive (and to `computer run`). |
| `expect` | yes | Regex on the rendered AX tree that marks success. The harness, not the model, decides pass or fail with it. |
| `window` | no | Window title; odax is started with `--window`, so render, find and actions stay in that window. |
| `web` | no | `true` starts odax with `--web` so web content is in the tree (needed for Safari tasks). |
| `url` | no | Start page. Before each run the harness loads `about:blank`, then this URL, in Safari's current tab. Safari only. |
| `ready` | with `url` | Regex on the AX tree that shows the page is loaded; the harness waits up to 20s for it. |
| `setup` | no | odax commands run before each run to reset the start state, such as `press button "Clear"`. They run before the clock starts. |
| `spoken` | no | Goal text spoken to Skydive with `say`; falls back to `goal`. |

Write `expect` against what odax actually renders: lines look like
`AXStaticText "391" @...`. Run `daemon/.build/release/odax serve APP` and, in another shell,
`daemon/.build/release/odax q 'render 400'` to see the tree. A good task has one unambiguous
result that cannot already be showing before the agent acts (experiment
11 replaced a task whose answer was also its first typed operand).

The Finder tasks need a Finder window titled `odbench`, reachable from the
sidebar, containing folders named `Reports`, `Photos` and `Archive`. The
repo has no script that creates it; those names come from the task
definitions.

## Proposing changes

- **Larger changes** (a new component, a new contestant, a change to the
  stopwatch or the command syntax): open an issue first so the approach can
  be agreed before you build it.
- **Small fixes** (a task, a bug, a doc correction) can go straight to a
  pull request.
- **One topic per pull request.**
- **Describe what changed and show evidence.** Paste the relevant
  benchmark output or run-log lines. For a speed or pass-rate change, give
  before and after numbers with the run count for each.
- **Benchmark claims state their conditions:** the number of runs per
  task, the machine and whether it was idle, the network if it was
  degraded, and the stopwatch caveats (typed text for OpenDive against
  speech for Skydive, where each clock starts). Keep small gaps in small
  samples labeled as noise, the way `experiments/README.md` does.
- Do not commit screenshots or keys. `.gitignore` already excludes
  `screenshots/`, `*.png` outside `docs/`, `*.jpg`, `.env` and `*.key`.

## Running benchmarks

OpenDive alone, every task, three runs each:

```bash
python3 agent/odrun.py --bench agent/testdata/tasks.json --repeat 3 --out results.json
```

It prints PASS or FAIL per run and a pass count with total p50 and max.
`--only REGEX` limits the tasks, and `--model` and `--effort` default to
`inkling-2-small` and `low`.

Head to head on the same AX stopwatch, one contestant per invocation:

```bash
python3 agent/h2h.py --contestant odrun --only calc --repeat 3 --out odrun.json
python3 agent/h2h.py --contestant computer --only calc --out computer.json
python3 agent/h2h.py --contestant skydive --only calc --repeat 3 --say-device "DEVICE" --out skydive.json
python3 agent/h2h.py --contestant manual --only calc-mul
```

h2h prints one JSON line per run. Contestant requirements:

- `odrun`: `CEREBRAS_API_KEY`, as above.
- `computer`: computer-cli's `computer` command on your PATH,
  `ANTHROPIC_API_KEY`, and the task's app on computer-cli's allowlist.
  Only Calculator and Finder tasks are mapped.
- `skydive`: the ChatGPT Mac app running with Skydive set up, and a way
  for Skydive to hear `say`. Pass an audio output that Skydive's microphone
  hears with `--say-device` (default "MacBook Pro Speakers"); a virtual
  audio device that is also Skydive's input avoids room noise (experiment
  11). List outputs with `say -a ?`. The harness refuses to start until
  the Mac has been idle for `--idle` seconds (default 60), presses Stop
  Skydive after every run, and stops the batch if a session will not start.
  Skydive plays audio and drives the screen, so run it on a Mac nobody is
  using.
- `manual`: a person gives any agent the goal; the clock starts at their
  last keyboard or mouse input before the app first changes.

Raw results for each experiment live in `experiments/` as
`results-expN*.json` and `run-expN.log`, with the write-up in
`experiments/README.md`. New experiments follow the same pattern.

## Conventions

- Test fixtures live in a `testdata/` directory next to the code that uses
  them (`agent/testdata/tasks.json`, `daemon/testdata/commands.txt`).
- Experiments are numbered and written up in `experiments/README.md` with
  the question, the code, the numbers, and how to read them, including
  failures and runs that did not produce a number.

## License

There is no LICENSE file yet; a license has not been chosen.
