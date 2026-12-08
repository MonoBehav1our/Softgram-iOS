# AGENTS.md

Guidance for coding agents working in this repository. The project guide is [`CLAUDE.md`](CLAUDE.md): how to build,
which simulators to use, how to drive them (XcodeBuildMCP) and the invariants of each subsystem. Read it first.

## Softgram quick start

Read the **Softgram — current handoff** near the top of [CLAUDE.md](CLAUDE.md) first. It records the current
workspace, local simulator and device setup, implementation map, pending review findings and verification status.
Use the inherited subsystem and visual guidance below as applicable. Preserve user changes and follow the user's
explicit delegation and build preferences. The user requested review and fixes of existing Softgram customizations,
without adding features or changing their intent.

## Multi-agent work and quota economy (explicit user preference)

**Latest user override (2026-12-06):** use `gpt-6.1-terra` with `low` effort for every helper.
The user explicitly requests more useful parallel work during stage 4. Keep separate file ownership;
do not manufacture duplicate work to consume quota. Stage-3 tests were explicitly cancelled: do not
restart them as part of this continuation. Stage-4 targeted checks remain authorized.


The user explicitly authorizes economical Luna/Terra helpers and asks the main model to wait silently during long
builds/tests. Apply this preference in future sessions; do not make an expensive orchestrator poll logs or narrate
repeated counters.

- Main agent: scope, architecture, integration, decisions on data safety, final review and a concise result.
- `gpt-6-luna`, low reasoning: log/process monitoring, bounded searches, straightforward documentation edits.
  Luna medium: small implementation or regression-test tasks with a precise API and limited files.
- `gpt-6.1-terra`, medium: a narrow code review, a moderately involved helper or UI inspection when tools exist.
  Use a more expensive model only when the actual problem warrants it; routine waiting never does.
- For a model override, spawn with `fork_turns="none"` and a short self-contained task: absolute workspace, relevant
  instructions, exact file ownership, API contract, acceptance criteria, allowed commands, and stop conditions.
  Do not copy the full conversation or giant logs into each helper. Reuse an existing helper for a related narrow
  follow-up when useful; start a fresh small context if its old task/context is no longer relevant.
- Usually use one implementation/review helper plus one cheap monitor, not three broad implementation agents.
  Parallelize independent files/checks inside the CURRENT stage. Do not start inventory, secret-chat or deleted-chat
  subsystems in parallel merely because slots are free. Never have two agents edit the same file concurrently.
  A read-only review means no source writes and no independent build unless explicitly assigned.
- Let helpers fix trivial mistakes in their OWN assigned files. Send concrete diagnostics for integration decisions;
  avoid repeatedly escalating a missing fixture helper or argument label to the expensive main model.
- Delegate each long command and its monitoring to one cheap helper. Redirect full output to `/private/tmp`, retain
  process/session IDs and the exact invocation. The main agent uses `collaboration.wait_agent` instead of polling.
  Monitor messages should contain ONLY an actionable failure or final completion, not repeated green progress.
  A successful progress message wakes the expensive model too. User-facing updates should report real findings.
- Distinguish build success, actual test execution, and UI verification. Do not count a run with zero tests as passed.
  Report skips and failures from XCTest summaries. `ReadMetricsContractTests.testR5...` intentionally waits 430 s;
  cold Lean `HistoryWorldTests` can compile for about 40 minutes. Neither alone proves a stall.
- Do not duplicate a running build/test because another agent cannot access its tool session. Session IDs may belong
  to a different agent; use the redirected log and OS PID. Preserve running work on a handoff, record it precisely,
  and stop monitoring/launching dependent commands unless the user asks to keep the monitor active. Only terminate
  a build when authorized or when a concrete safety/resource problem requires it.
- Prefer one final required suite after a stable batch of changes. Start with targeted regression tests, then run
  required checks; repeat broad checks only after a new change/failure warrants them. Preserve prior evidence.
- Avoid concurrent Bazel commands in the same output base. If independent validation actually saves time, use an
  explicitly separate output root AND `--symlink_prefix`, with the shared disk cache. Watch disk use before creating
  more caches. **Make.py currently ignores `--bazelArguments`**, so it cannot pass a symlink prefix: use direct Bazel
  when isolation requires it. Do not overwrite the main `bazel-bin/out/testlogs` links accidentally.
- Save a handoff in the current section of `CLAUDE.md`: what changed, verified versus pending, active command/PID/log,
  next exact action, untouched user data, and limitations. Preserve all earlier uncommitted/untracked work. No push,
  wholesale reset, user-app replacement, or feature-scope expansion is implied by a request to continue.

## Visual features and animations: judge them from recorded frames

A green build and passing unit tests say nothing about how a change looks or moves. For any visual change, and always
for one that animates, record the simulator while it happens, turn the recording into images of its frames labelled
with their index and time, and evaluate the animation from those before calling the work done. Unit tests pin the
model (a choreography's values, a layout's frames); only the frames show what is drawn: what is clipped, what pops in,
what moves together and what lags, where it overshoots and whether it settles.

### 1. Know what correct looks like first

Write down, before recording, what the frames should show: which elements move, which move together, the direction,
roughly how long, whether a spring should overshoot and how many times, what must never be visible (a gap, a clipped
edge, an element standing still while its neighbours move). The evaluation is a comparison against this; without it
the frames only get described.

### 2. Record

Recording is passive: it does not touch the installed app or its state. Installing or replacing the app is not; follow
`CLAUDE.md` and the user's standing instructions on which simulator an agent may install on, and otherwise ask the user
to install the build and then record what they or you trigger.

```sh
U=<simulator udid>                       # xcrun simctl list devices booted
OUT=<scratch directory>                  # not the repo
xcrun simctl io "$U" recordVideo --codec=h264 --force "$OUT/anim.mp4" > "$OUT/rec.log" 2>&1 &
REC=$!
until grep -q "Recording started" "$OUT/rec.log"; do sleep 0.1; done
# … trigger the animation: XcodeBuildMCP taps/swipes, a deep link (xcrun simctl openurl), or ask the user …
sleep 1                                  # let it settle on camera
kill -INT $REC; wait $REC                # SIGINT finalizes the file
```

- Use `simctl io recordVideo`, not XcodeBuildMCP's `record_sim_video`: the latter resamples to a fixed rate (30 fps by
  default), which hides exactly the frame-level detail being looked for.
- The recording is **variable-rate**. The simulator writes a frame only when the screen changes, stamped with its own
  time (1/600 s units), at the display's rate while something moves (16.7 ms median on an iPhone 17 / iOS 26.5
  simulator, 10 ms on the iPhone 18 Pro / iOS 27 one; the script prints it). A still screen produces no frames, so a
  stall appears as one long interval, and time must always come from a frame's timestamp, never from its index. It
  also writes the odd near-copy a few ms after a frame.
- **Take the timestamps from `ffprobe`, never from `ffmpeg`.** The file can carry a duplicated timestamp, after which
  `ffmpeg` (its `showinfo`, its `select` on `t`) falls back to each frame's decode time, seconds behind (measured:
  11.66 s, then 8.07 s for the next frame); the frames themselves still come out in order. The script handles this;
  anything hand-rolled must too.
- Frames are the device's pixels (3x: a 402 × 874 pt screen records at 1206 × 2622).
- A tap at a point, where XcodeBuildMCP offers only element taps: `axe touch -x X -y Y --down --up --delay 0.08
  --udid "$U"` (points). Issue it in the same shell command as the recording, so the tap lands a known time into it.
- Record the whole gesture with a little still time on both sides, once per path the change touches (open and close,
  each entry point, light and dark, with and without the optional content), and in slow motion only in addition to
  real speed, never instead: timing is part of what is being judged.

### 3. Turn it into frames

```sh
python3 tools/animation_sheet.py "$OUT/anim.mp4" "$OUT/sheet" --start 0.4 --end 1.6 \
  [--crop X,Y,W,H] [--track NAME=X,Y,W,H ...] [--tile-width 200] [--columns 8] [--rows 4]
```

All geometry is in points (the recording's pixels over `--scale`, 3 by default): `--crop`, `--track` and every number
it prints.

It writes, into the output directory:

- `sheet-NN.png`: every frame in the range, tiled in time order, each labelled `#index  t=seconds  +ms since the
  previous frame`, with flagged frames framed in red. Open them with the image-reading tool.
- `motion.png`: per frame, how much the picture changed since the previous frame (bars), the interval since the
  previous frame (dots, dashes at the median) and how far the picture still is from the last frame (green line).
- `tracks.png` (with `--track`): each tracked region's offset from its resting place per frame, one line each.
- `frames.tsv`: the same numbers per frame, with the region that changed and each track's offset and match error.
- `frames/NNNNN.png`: the frames themselves, numbered as on the sheets.

and prints a summary: when the motion starts and stops, when it comes within 2% of its resting state for good, every
time it passes its rest and comes back out (a spring's overshoot, an oscillation), every flagged frame, each track's
path and how far apart the tracks ever are:

- `gap`: an interval over 1.5x the median while the picture changes by at least 5% of the clip's largest change: a
  frame drawn late, or a stall (a spinner or caret drawing at its own lower rate is not counted).
- `jump`: a frame that changed over 3x as much as the frames around it: a snap, a teleport, something appearing or
  vanishing at once in the middle of smooth motion.

**Tracks are the precise instrument.** `--track NAME=X,Y,W,H` names a region of the LAST frame (the rest; for
something leaving, a close, pass `--track-reference first` and name it in the first frame); in every frame the script finds where that content stands, shifted vertically, and reports the offset in points: negative
above its rest, positive below, 0 at rest. One track gives an element's real path (where it starts, how far past its
rest it goes, when it is within 1 pt); several give "these move together" as a number: in every frame where all are
found their offsets must agree. Pick each region inside one element, with texture (text, icons, edges), clear of
anything that moves differently, and get its coordinates from the last frame (`frames/` holds it at points scale).
Matches are only as good as the template: text that is still changing size or colour, or that lies over content
changing behind it (a photo, a pattern fading in), reads as not found (`-`) or, worse, as a confident wrong offset in a
handful of frames; rows that look alike (list rows) can match one another. Trust a stretch where several tracks
agree, and check a disagreement on the sheet before reporting it.

Use `--start`/`--end` to keep only the motion (the summary's times are the recording's own clock) and `--crop` to look
at one part of the screen: the distance-from-rest curve and the change bars measure whatever is in the picture. Mind
the scale: a 200 px tile of a 402 pt screen is half a pixel per point, so a 9 pt overshoot moves 4–5 px on the sheet;
crop and raise `--tile-width` until the motion being judged is visible.

### 4. Evaluate

- **Shape.** The green line is the motion's shape: an ease-out falls to 0 and stays; a spring falls, touches its rest
  and rises again by its overshoot before settling, once per oscillation; a step in it is a hitch. Compare the summary's
  duration, settle time and passes with what was intended. The pass percentages are of the picture's difference, not
  of the travel distance: use them to tell whether it overshoots and how many times, and read the amount off the
  frames.
- **Togetherness.** For "these move together", track each element: elements that move as one stand at the same
  offset in every frame, overshoot included, which the summary's pairwise "apart by at most" states. An element that
  rests while its neighbours move, arrives a frame late or overshoots alone is the defect class this catches. Elements
  on one spring but with different travel overshoot in proportion to their travel: same phase, different amplitude.
- **Every flagged frame.** Open the tiles around it and say what it is. A `jump` can be legitimate (an element meant
  to appear at once); a `gap` on the simulator can be the Mac's. A gap that recurs at the same point across several
  recordings is the app's; frame pacing itself is confirmed on a device, not the simulator.
- **The frames, not just the numbers.** Read the sheets end to end for what no metric sees: clipping, a wrong z-order
  for a frame, a colour flash, text re-wrapping mid-flight, an element drawn twice during a hand-over.

Report findings with their evidence, by frame: "#23–#31 (t=0.512–0.645): the list stays at rest while the buttons
overshoot 9 pt" names something another agent or the user can open and check. A claim about an animation without frame
references has not been verified.

## Animated text: anchor it, never animate its size

A text view draws its contents once, at its size. Animating its bounds (`transition.setFrame` or `setBounds` under an
animated transition, or being a child of `VStack` / `HStack`) scales those contents from the old size to the new one.
A text that changes in an animated update ("32,6 MB" → "0 B / 32,6 MB") is then drawn squeezed or stretched for the
animation's first frames: the new text in the old width, widening as the bounds animate. Give the size at once and
animate only the position, about the corner the text is pinned to:

```swift
if view.superview == nil {
    view.layer.anchorPoint = CGPoint()  // the corner the text is pinned to: here its top-left
    self.addSubview(view)
    view.bounds = CGRect(origin: CGPoint(), size: frame.size)
    view.layer.position = frame.origin  // the first placement is not animated either
} else {
    view.bounds = CGRect(origin: CGPoint(), size: frame.size)  // at once, never animated
    transition.setPosition(view: view, position: frame.origin)  // only the layout's real movement animates
}
```

- **Anchor at the edge the text is aligned to**, and position by that point:
  - left-aligned text: `(0, 0)` at `frame.origin`;
  - right-aligned text (an amount at a row's end): `(1, 0)` at `(frame.maxX, frame.minY)`;
  - centred text: `(0.5, 0.5)` at the frame's centre.

  The new size then grows away from the pinned edge at once.
- **In a `CombinedComponent` body, `.anchorPoint(_:)` on a child does this.** Given an anchor point,
  `ComponentTransition.Update.default` (`ComponentFlow/Source/Base/ChildComponentTransitions.swift`) sets the bounds at
  once and animates the position, which `.position(_:)` must then give as the anchor's point.
  - **`VStack` and `HStack` set no anchor point**, so they animate their children's bounds. Don't put a text whose
    size changes in animated updates into one: lay it out yourself.
  - Examples: `ListSwitchItemComponent`, `LinkListItemComponent`, `SpeechToTextLanguageTitleComponent`.
- **A text that should change smoothly** (one value turning into another) crossfades two views: never scale one.
- **Verify from the frames** (above). Crop to the text and raise `--tile-width` until its glyphs are readable. The
  defect is the first frames after the change: the text is narrower or wider than at rest, its letters squeezed or
  spread.
