# DigiSuite Implementation Log

Working state, debugging history, and open issues for the DigiSuite iOS radio modem
app. Written for **agent consumption**: read this before touching modem, DSP, audio,
or sequencing code — it records what the current architecture is, what already broke
in the field and why, and what is still unresolved. Update this file when finishing
significant work so the next invocation starts from the real state.

Environment constraint that shapes everything below: **there is no Swift toolchain in
the development environment.** Nothing can be compiled or tested locally. All
verification happens through the user running builds/tests on their Mac and device,
and through structural checks (brace-balance scripts) after edits. Do not claim
something compiles; ask the user to run the build command in the Build/test section.

## Current state (2026-12-03)

Two modems work end to end on device: **FT8** (receive, transmit, and a WSJT-X-style
auto-reply sequence) and **SSTV** (ten modes, VIS auto-detect on receive, selectable
submode on transmit). RTTY is architecture-reserved only. FT8 is the default mode.
History is local-only and holds exactly two kinds of entries: completed QSOs (FT8
ones captured via the end-of-QSO "Log QSO" sheet, SSTV ones logged manually from a
completed picture) and received SSTV pictures — decoded and sent lines are never
stored (legacy text entries are dropped on load). Logged QSOs can be exported as an
ADIF file through the iOS share sheet. Reception is foreground-only; PTT is a
right-channel VOX tone.

### Architecture map

| File | Role |
| --- | --- |
| `DigiSuite/Services/FT8Decoder.swift` | ft8_lib port (monitor.c/decode.c/ldpc.c). 2x time/frequency oversampled waterfall at 12.8 kHz internal; GridTracker-style slot grid; os_log category `ft8`. |
| `DigiSuite/Services/FT8Encoder.swift` | 79-tone generation with configurable carrier (200-2999 Hz). |
| `DigiSuite/Services/FT8Message.swift` | 77-bit message codec incl. type-4 nonstandard calls; callsign hashes remembered at 22/12/10-bit widths. |
| `DigiSuite/Services/FT8Constants.swift` | LDPC tables, Costas, Gray map. |
| `DigiSuite/Services/RadioAudioService.swift` | Capture (route rate -> 12 kHz decimation in the drain, 10 s ring, 1.5 s tap watchdog, auto-resume, config-change recovery), feed suppression for transmissions (engine/session untouched), transmission playback through the capture engine's permanently-connected player (`playTransmission`), standalone `.playback` player only for TX from idle; os_log category `audio`. |
| `DigiSuite/Services/RadioReceivePipeline.swift` | Serial pipeline: mode decoder + shared spectrum analyzer. Fed on the dedicated `radio.receive.decode` queue, never on the drain queue. |
| `DigiSuite/Services/SpectrumAnalyzer.swift` | Waterfall source: averages 4 hop spectra per display line (~1 line/s), WSJT-X `m_waterfallAvg` style; 180-row history covers ~3 minutes. |
| `DigiSuite/Services/Robot36Decoder.swift` | SSTV mode catalog + `SSTVDecoder` (VIS auto-detect, 1 ms frames). |
| `DigiSuite/Services/Robot36Encoder.swift` | `SSTVEncoder`/`SSTVTransmitter` for all ten modes. |
| `DigiSuite/Views/RadioModemRootView.swift` | View model + all UI. Contains the FT8 auto-reply state machine (port of WSJT-X `processMessage`/`genStdMsgs` policy), the slot scheduler, the coalesced UI flush, the station-identity sheet; os_log category `sequence`. |
| `DigiSuite/Services/RadioHistoryStore.swift` | Local persisted history: completed QSOs (`QSORecord`, one entity per QSO) and received pictures; legacy text entries dropped on load; coalesced (max one write per 2 s) background persistence. |
| `DigiSuite/Services/ADIFExporter.swift` | ADIF 3.1.4 text export of logged `QSORecord`s (UTC dates, oldest-first, WSJT-X `QSOToADIF` field layout); handed to the share sheet from History. |
| `DigiSuite/Models/RadioModemModels.swift` | Shared types incl. `DecodedText(sentByMe:)`, `FT8TransmitPeriod`, `FT8QSOProgress`; `QSORecord` now carries mode/times/grids/reports/source picture id with backward-compatible decoding. |

### Sample-rate architecture (matches both references)

WSJT-X requests 12 kHz from the OS directly (`ws-3.3.0/src/ws/Audio/soundin.cpp:62`,
`format.setSampleRate(12000 * downSampleFactor)`) and only decimates when the hardware
forces it. GridTracker's FT8 plugin consumes a 12 kHz worklet stream (`audio12`;
`ft8wasm.c` compiled with `SAMPLE_RATE 12000`). iOS cannot hand over the mic at
12 kHz — the input node runs at the hardware route rate — so DigiSuite's drain
decimates 48 kHz -> 12 kHz with a 63-tap FIR, and everything downstream (waterfall,
decoders) runs at 12 kHz like the references. The FT8 decoder additionally resamples
12 k -> 12.8 k internally only because vDSP wants power-of-two FFT sizes (the
reference uses a non-power-of-two kiss FFT at 12 kHz).

### FT8 auto-reply sequence

Tapping a decoded message (when callsign + >=4-char grid are set; otherwise the
station-identity sheet appears and arms on Done) stays on the RX pane, sets the
opposite TX period of the received station's slot, and arms: the reply fires in the
current slot if we are < 2.5 s into it (at its +0.5 s lead-in, else immediately),
otherwise the next matching slot. Each transmission gates the decoder feed (the
capture engine and audio session keep running untouched; the drain drops captured
audio while keeping the stream clock advancing) and plays through the capture engine
(hosted playback on the player that has been connected since engine start — zero
session, category, or graph changes). Own message recorded into the decoded pane
in red; the feed re-opens ~1.8 s before the station's next slot. Decodes drive the WSJT-X processMessage decision table
(grid -> Tx2, report -> Tx3, R+rpt -> Tx4 RRR, RRR/RR73 -> Tx5 73, their 73 ->
complete). Nonstandard own calls use the genStdMsgs type-4 forms. A 6-minute no-decode
watchdog (WSJT-X Tx watchdog default) halts it; the red "Stop TX" button appears next
to RX while sequencing.

### Build/test

```bash
xcodebuild -project DigiSuite.xcodeproj -scheme DigiSuite \
  -destination 'generic/platform=iOS Simulator' -configuration Debug \
  build-for-testing 2>&1 | tee /tmp/digisuite-build.log \
  | grep -E "error:|BUILD (SUCCEEDED|FAILED)"
```

`build-for-testing` compiles both app and test targets. Unit tests
(`DigiSuiteTests/RadioModemSignalTests.swift`): FT8 message round trip, compound
callsign forms, encoder symbol count, FT8 decoder audio round trip (second UTC slot),
SSTV VIS starts per mode, resampler, waterfall line averaging. Performance behavior
must be judged in **Release** — Debug is `-Onone` and historically cannot decode.

### Field diagnostics

All diagnostics are `os_log`, subsystem `com.github.chrbayer84.DigiSuite`,
categories `audio` (capture/session), `ft8` (grid + slots), `sequence` (TX cycle).
They are visible in Console.app even in Release builds. Key lines: `slot <epoch>
blocks= decoded= peak= floor=`, `slot grid anchored/snapped`, `stream anchored /
re-anchored`, `buffer overflow`, `no audio for N s; restarting capture`, `input wedged,
restart attempt N`, `capture resumed after N s gap`, `sequence armed/fire/TX done`,
`sequence TX failed`, `reception resumed after transmission`. During a QSO the
`input route=` line must NOT reappear (the engine is never restarted mid-cycle; it
logs only on a fresh receive start). Note: expressions inside `Logger` interpolations get
closure-capture semantics — instance properties need explicit `self.` there (recurring
compile-error source).

## Encountered issues and their fixes

Ordered roughly chronologically; each entry records the mechanism, not just the patch,
so the same failure mode is recognized instantly if it reappears.

1. **Real FT8 signals never decoded (simulator/self-test passed).** The decoder lacked
   ft8_lib's 2x time/frequency oversampled waterfall. The app's own encoder emits at
   an exact FFT bin, which hid the bug: the round-trip test exercised the message
   codec, never the audio decoder. Fixed by porting `monitor.c`'s oversampled
   waterfall and sub-bin/sub-symbol candidate search; added a true audio round-trip
   test.

2. **TX OSStatus -50.** `.playback` category rejects Bluetooth options on device;
   fixed by dropping them and deactivating the session before every category change.

3. **Test bundle wouldn't load on device** ("missing code signature"):
   `CODE_SIGNING_ALLOWED = NO` on the test target. Removed (user-approved; signing
   settings are user-owned per AGENTS.md).

4. **Decode-triggered UI stalls.** Every decoded message re-encoded the entire
   history to JSON and wrote it to disk on the main thread — O(history) work per
   decode, worsening over time. Fixed with coalesced background persistence
   (max one snapshot write per 2 s on a utility queue).

5. **Main-thread publish flooding.** Pipeline results were published per 10 ms chunk
   (~100 publishes/s). Fixed with a lock-buffered coalescer: at most one pending
   main-thread flush, scheduled at >= 100 ms spacing.

6. **Unoptimized-build slowness (Debug could not decode).** Per-slot noise estimate
   sorted ~99k cells unconditionally, twice; the candidate search ran full-band with a
   bounds-checked accessor per bin. Fixed: strided noise sampling computed only when a
   candidate decodes, search restricted to the reference band (`ft8_init(100, 4000)`)
   with direct-indexed sync scoring (~20x less work per slot).

7. **Overflow death spiral.** When the drain stalled, lost audio was re-fed as
   silence — which multiplied the backlog instead of clearing it (losses grew to
   21 s/tick). Fixed: losses <= 1 s are bridged with silence; anything larger drops
   the audio and re-anchors the stream (decoder detects the jump and resets).

8. **Reply-cycle decode loss (guard).** Capture resumes only ~0.2 s after our
   transmission ends, but the decoder demanded 1.6 s of pre-slot audio, so every RX
   window of the cycle failed. The window already clips to available audio; the guard
   now only requires reception before the message starts (slotStart + 0.5).

9. **Reply-cycle decode loss (slot targeting).** The slot target was recomputed every
   block from accumulated timestamps and deduplicated with a set; any divergence
   between that math and the held audio left all later slots untargeted — decodes
   stopped permanently during plain RX. Ported GridTracker's collector discipline
   (`mmdFtx.js`): anchor the slot grid once when audio begins, advance by whole slots,
   snap back if it falls out of reach, re-anchor on stream jumps, skip cleanly when a
   slot's audio is missing. `decodedSlots` set removed.

10. **Long-RX drain starvation (the ring cascade).** Field log showed repeating
    ~314 ms overflows per 10 ms tick — i.e. the drain tick only ran every ~400 ms.
    Cause: the watchdog's `engine.stop()/start()` ran synchronously ON the drain queue
    (~300-500 ms each with a wedged input), so a dead input blocked the drain, the
    10 s ring saturated, and ~98% of captured audio was discarded (waterfall stalled,
    in-band peak collapsed 40 dB). Fixed by moving all session/engine work in
    `resumeAfterInterruption` to the engine queue, and capping restart attempts at 4
    (reset when taps return healthy) before stopping with an error.

11. **Wedged input after TX.** After a transmission the capture engine can come back
    running but delivering no taps (session churn with TRRS interfaces). Detection at
    5 s was too slow: it cost every RX period of the cycle its first seconds, forced a
    re-anchor, and pushed the slot grid past the next TX pause — so no slot could ever
    complete while sequencing ("decodes never come back during TX"). Fixed: watchdog
    threshold 1.5 s (taps arrive every ~20 ms when healthy), catching the wedge inside
    the 2 s silence-bridging window so the timeline never re-anchors; the TX fire also
    pauses reception unconditionally.

12. **Waterfall render cost.** Per-cell `Path.fill` plus a `Color` allocation
    (~11.7k per frame at display rate) saturated the render pipeline; the device
    thermal-throttled after minutes and everything downstream starved. Fixed: cells
    batched into one path per quantized palette bucket (32 fills/frame). Later also
    decimated to averaged display lines (4 hop spectra per line), matching WSJT-X
    `plotter.cpp` `m_waterfallAvg`. The hop was widened from 768 to 3072 samples so a
    line spans ~1 s instead of ~0.25 s: 4x fewer DFTs and redraws, and the 180-row
    history now covers ~3 minutes of passband instead of ~45 s. The waterfall
    intentionally freezes during transmit (history preserved) and is only cleared by
    the Clear button.

13. **Compound callsigns were useless on air.** `pack28` hashed nonstandard calls
    (e.g. W1/DL4YA) into `<...>`, which no receiver could resolve. Ported WSJT-X's
    genStdMsgs policy: type-4 forms carry the compound call as clear text and teach
    its hash (`<DX> MYCALL` as Tx1, `CQ MYCALL` without grid for CQ), RRR/73 use the
    base callsign. Codec fixes: strip display brackets before hashing (the charset
    rejects `<>` and hashed them to 0), reject brackets in type-1 so those forms fall
    through to the type-4 packer, remember decoded calls at all three hash widths.

14. **Reply aimed at the wrong slot.** `ceil(now/15)` skipped the slot the tap landed
    in; a tap 0.3 s into one of our own slots waited two slots. Fixed: use the current
    slot when ours and < 2.5 s in (fire at its +0.5 lead-in, else immediately — the
    message still ends before the next slot's signals).

15. **Auto-sequence stopped on RRR instead of sending 73.** The processMessage port
    completed the QSO whenever a RRR/RR73 arrived while the progress was ROGERS
    (we had already sent RRR), calling `completeTxSequence()` — which bumps the
    generation and cancels the already-scheduled Tx5. WSJT-X's
    `processMessage` (mainwindow.cpp) instead always answers RRR/RR73 with Tx5 (73),
    regardless of progress; only a plain `73` received while in ROGERS/SIGNOFF ends
    the QSO with no reply. Fixed to match: RRR/RR73 -> Tx5 73; plain 73 (ROGERS or
    SIGNOFF) -> complete. Tapping the RRR worked only because the tap re-armed from a
    different progress state.

16. **Recurring compile-error classes** (no local compiler, so caught by the user's
    builds): `String` literal ranges need `ClosedRange<Character>` annotation;
    `ToolbarItemPlacement` is `.confirmationAction`; os_log interpolations need
    explicit `self.`; one edit left an orphaned closure tail that closed the class
    early. Mitigation: a brace-balance script is run over every structurally edited
    Swift file before committing.

17. **Post-TX dead input + fictional timeline (the reply-cycle killer).** After a
    transmission the capture came back *taps flowing but content-dead* (peak
    -57/floor -75 dB, ~18 dB range, no decodes for 90+ s), then the ring cascaded
    with the slot grid crawling on dates ~90 s behind wall time ("slot grid anchored
    next=2800 first=2795" while the clock read ~2890). Two independent root causes:
    (a) **Per-cycle session churn**: every TX tore down and rebuilt the whole capture
    (engine stop, session deactivate, `.playback` round-trip, restart) — the iOS
    session/input unit comes back degraded from that rapid churn, and only a manual
    stop/RX (slow deactivate + reactivate) recovered it. Fixed by never touching the
    session during the cycle: the sequence's "pause" now only *suppresses the decoder
    feed* (the drain resamples and drops captured audio, advancing the stream clock),
    and the transmission plays *hosted* on the capture engine (player node moved
    between engines with attach/detach; zero session or category changes). (b)
    **Epoch-based block dating**: the decoder dated each block as
    `streamStartEpoch + localCount x 0.16 s`, so after any reset or jump-clear the
    count restarted at zero and the timeline *rewound to the epoch* (a mid-TX reset
    anchored "2723" 47 s in the past; after each loss-re-anchor the grid crawled
    "first=2795" forever). Fixed by dating each block from the chunk that carried
    its samples (`rawBufferStartDate`). The >1 s loss path also used to relabel the
    ring's stale backlog as "now" (back-dating the whole stream); it now clears the
    ring and drops the batch so the next tick starts truthfully at the wall clock.

18. **Recurring degraded input in pure RX.** Field result after the churn fix: a
    manual stop/RX recovers the dead input, but it *degrades again within minutes
    of pure receive* — so the per-TX session churn was a trigger, not the root
    cause. The signature (floor ~10 dB above the session's healthy baseline, no
    signals, taps flowing) is an iOS input-side state change; the suspects are
    silent mode reversion (AGC re-engaging), an input-port switch, or a stale tap
    after a wired-headset re-enumeration. Three-layer response:
    (a) handle `AVAudioEngineConfigurationChange` (previously unhandled — the
    canonical signal that the input's I/O changed under the engine): remove tap,
    stop engine, reinstall tap against the current format, restart; engine work on
    the engine queue, shared state (inputRate/resampler) via the drain queue.
    (b) a decoder content watchdog: a leaky floor baseline (self-calibrating,
    rises 0.25 dB/slot) with the trigger `floor - baseline > 6 dB && peak -
    floor < 25 dB` for 6 consecutive slots emits `.inputDegraded`; the view model
    then performs the user's proven remedy automatically (full capture stop +
    start), capped at 3 attempts per episode and reset by the first decode that
    proves recovery. (c) before restarting, `logSessionState` records the live
    session mode, category, and input port — the smoking gun: `mode=default`
    means mode reversion, a changed `input=` means a port switch, unchanged
    configuration means the input unit itself degraded (and the config-change
    notification missed it).

19. **TX crash: 'player started when in a disconnected state'.** The first hosted-
    playback design wired the mixer/output into the *running, input-only* capture
    engine at fire time. CoreAudio renegotiated the render graph for the new output
    path: the engine stopped itself (`Engine is not running ... Cannot play yet!`),
    the input wedged, the watchdog restarted the engine, and that restart left the
    player node disconnected while the player's own bookkeeping still believed it
    connected — the next `play()` threw an uncaught NSException. Fix: the canonical
    full-duplex graph — the transmission player is attached and connected (12 kHz
    stereo, mixer -> output) at capture start, BEFORE the engine ever runs, so a
    transmission is only `scheduleBuffer + play`: no session, no category, no graph
    changes at TX time, and no state in which the player can be disconnected. All
    transmit audio funnels through one view-model facade: capture engine while
    receiving, standalone `.playback` engine otherwise. The standalone
    `RadioAudioPlayer.stop()` is now a no-op when idle — its teardown deactivates
    the shared session, which would otherwise kill a running capture.

19. **Starved GCD timers: the drain-timer death spiral and the late-decode state
    machine.** The loss arithmetic in the field log is conclusive: each
    `buffer overflow: ~N ms lost` line loses exactly `(tick interval - 85 ms)`, so
    the 10 ms repeating DispatchSourceTimer on the drain queue was actually firing
    at 100-800 ms within minutes of a fresh start (the 10 s ring silently fills at
    the deficit rate, then loses audio forever while the waterfall keeps scrolling
    on the trickle — "audio no longer coming in" with floor pinned at line hiss).
    The same starvation hit the *decode event path*: decoded messages were applied
    to the state machine through the UI flush's `asyncAfter(0.1)` timer, and one
    resume scheduled for wall T+1.8 ran ~30 s late (grid anchored `first=0043`
    when the TX ended at 0013) — the DX's `DL4YA WA4YA RRR` was decoded on time but
    applied only after the next fire had re-sent step 3, so the 73 was never armed
    automatically. Fixes:
    (a) **Tap-driven draining**: every tap callback schedules a drain pass on the
    processing queue; the pass empties the ring in bounded 4096-sample slices (same
    lock hold times as before). The audio path no longer depends on any GCD timer;
    the repeating timer remains only as a 500 ms staleness/loss watchdog.
    (b) **Decode events go straight to the main queue** (queue semantics, not
    timer semantics) the moment the decode produces them; only spectrum rows ride
    the coalesced flush.
    (c) **Loss-health auto-restart**: an exponentially-decaying (tau ~20 s) total
    of ring losses crossing 1 s fires `onDegradedInput`, and the view model
    performs the user's proven remedy (full capture stop + start), capped at 3
    attempts per episode and reset by the first real decode. The decoder's
    floor-elevation watchdog now uses a decaying counter (interleaved
    silence-inserted windows no longer reset it) and dropped the peak-gap
    condition that kept it from ever firing during the measured death.
    (d) The processMessage decision moved into the pure, unit-tested
    `FT8ReplyDecision` (RadioModemModels.swift) with the reference's matching
    semantics (addressee by base call or "DE", partner by call/base — a no-op for
    plain calls, correct for compound forms later).

20. **Tap-scheduled GCD passes starved too: all capture processing moved INTO the
    tap callback.** The tap-driven-pass build lost audio within *seconds* of every
    capture start (the field log's header also revealed a Debug/-Onone build):
    the per-tap `processingQueue.async` passes were serviced at 200-1400 ms
    intervals, the 10 s ring filled immediately, and the loss trigger began
    restart-looping (its cap was defeated by the reset-on-any-decode). The fix is
    to make the real-time callback own the audio path: the tap drains and processes
    its delivery immediately — the FIR resample of 1024 frames costs ~tens of µs
    against a ~21 ms render budget — so the ring is only an interruption bridge and
    overflow losses are structurally impossible. No GCD timer or worker is in the
    audio path anymore; the 500 ms timer watches only tap staleness. Cross-thread
    state is explicit: resampler/counters are tap-confined; suppression, pending
    input format (config-change recovery), and re-anchor requests go through a
    small state lock the tap applies; interruption silence still rides the ring's
    own lock. Second consequence of the same log: the decode side fell tens of
    seconds behind (chunks queued faster than the pipeline consumed them),
    lagging the waterfall hopelessly — the tap now also gates emission on decode
    progress (`noteDecodeProgress`): when the consumer is more than ~2 s behind,
    fresh audio is dropped (clock keeps advancing) so latency stays bounded; the
    FT8 decoder's jump-reanchor handles the resumption. The restart machinery
    gained a 30 s cooldown and only re-arms its attempt budget after the input
    demonstrably holds up for 60 s after a restart.

21. **Post-TX decode deadlock: the latency gate compared dates, not depth.** The
    first optimized-build field log showed every receive period of a reply cycle
    producing zero decodes (no slot lines at all) until a manual stop/RX. The emit
    gate dropped any chunk dated more than ~2 s past the newest date the decode
    side had consumed — but during a suppressed transmission nothing is consumed,
    so the reference date froze pre-TX while fresh audio is (truthfully) dated
    post-TX: every resumed chunk measured "16 s behind" and was dropped forever
    (dropped chunks never advance the reference — a deadlock only a full restart
    reset). Fixed by counting depth in 12 kHz output samples instead of dates:
    `emittedOutputSamples` (tap, advances only on emit) minus
    `consumedOutputSamples` (decode side, `noteDecodeConsumed(upTo:)` after each
    chunk). Suppression freezes the emitted counter instead of opening a date gap,
    so a resumed feed flows immediately; the gate still bounds the consumer's
    real backlog at ~2 s.
    The same log falsified the decoder's floor-elevation watchdog: the station's
    healthy noise floor swings ±10 dB with band conditions (its baseline anchored
    to one quiet settling slot at -112 dB and then "recovered" a healthy -68 dB
    band mid-QSO). The watchdog was removed — the deterministic ring-loss trigger
    covers the starve mode, and the degraded-input family has not recurred since
    the session-churn fixes.

### ADIF export and manual SSTV QSO logging (2026-12-04)

`QSORecord` gained `mode`, `startedAt`, `myGrid`, `dxReport`, and `sourceID`; the
history index persists them as optional fields, and old `history.json` entries still
decode (mode defaults to `.ft8`). FT8 logging records the QSO start when a tap arms
a fresh exchange and captures the partner's signed report (`R-15` -> `-15`) as
`dxReport`, while the existing `report` remains our sent report. A completed SSTV
picture now offers a "Log QSO" action in History; it opens a small sheet for the DX
call (required), grid, and sent report, then stores one `.robot36` QSO carrying the
picture's `sourceID` so the same picture cannot be logged twice. The History toolbar
"Export ADIF" button writes all QSOs oldest-first as ADIF 3.1.4 to a timestamped
temporary `.adi` file and presents `UIActivityViewController` (iOS share sheet), not
`.fileExporter`. The format is a Swift reimplementation of WSJT-X's
`LogBook::QSOToADIF` record layout and `WorkedBefore::add` header/EOR writer (see
`ADIFExporter.swift`); no C++ was copied.

## Open issues

- **Field verification pending** for this round (tap-resident processing, the
  sample-count latency gate, FT8ReplyDecision): needs a live multi-slot reply
  cycle plus a long RX soak on the optimized build (Debug now compiles the app
  target with -O; the last log showed the optimized decode working — slot decodes
  on schedule, `decoded=1` with clean peak/floor). Expect NO `buffer overflow`
  lines (the tap drains its own delivery), NO `capture starved` triggers in
  normal operation, and — the specific regression this round closes — slot
  summaries during EVERY receive period of a reply cycle (`slot ... decoded=` at
  each DX slot, starting ~1.5 s after `reception resumed after transmission`).
  The RRR -> 73 advance is unit-tested
  (`testFT8ReplyDecisionStandardExchange`); one live exchange should now walk
  Tx1..Tx5 automatically without re-firing the same step.
- **Residual unexplained starvation**: in the incident log the drain tick ran ~285 ms
  apart for ~60 s (losses growing ~200 ms per tick) with no code-level owner on the
  drain queue. The churn fix removes the observed trigger (the degraded input), and
  the honest re-anchor makes any recurrence self-healing, but the ~10 s initial
  blockage was never explained. If it recurs, profile with Instruments Time Profiler
  in Release and check the `audio` category for the tick cadence.
- **"React to all messages / pre-fill TX values" (user request) is only partially
  implemented.** Tapping any decoded message works (CQ and non-CQ, via the
  processMessage table), and tapping without a configured station identity opens the
  setup sheet — but there is no *automatic* pre-fill of the TX fields when a station
  calls us without a tap, and `extractDXCallsign` has no verified handling of
  compound/bracketed senders.
- **The long-RX stall may have had additional contributors** beyond the drain
  starvation (thermal effects under sustained render load were plausible before the
  render fix). If stalls recur, profile with Instruments Time Profiler on the device
  in Release; the A/B diagnostic: dBFS meter updating while the waterfall is frozen
  points at the decode/render side; both frozen points at the capture side.
- **Unbounded growth**: the decoded pane and history items grow without cap
  (LazyVStack mitigates rendering; the JSON index grows forever). Consider caps if
  long monitoring sessions become the norm.
- **Testing gap**: no automated test exercises the reply sequence scheduling (slot
  boundary math, feed suppression/resume, re-anchor paths) — all of that is
  field-verified only.

## Attribution

FT8 modem code is a Swift port of GridTracker2's vendored `ft8_lib`
(`gridtracker2/src/wasm/ft8/ft8_lib/`, BSD-3-Clause), with message-policy decisions
ported from WSJT-X (`ws-3.3.0/src/ws/widgets/mainwindow.cpp`,
`genStdMsgs`/`processMessage`/`genCQMsg`, GPLv3; behavior ported, not copied —
in-file comments record the basis). The WSJT-X and GridTracker2 trees are references
only and must not be modified for this app.
