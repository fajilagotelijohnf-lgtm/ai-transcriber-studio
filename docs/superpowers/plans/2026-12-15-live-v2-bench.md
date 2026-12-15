# Live v2 speed gate: replay benchmark results

Plan Task 5, spec §6. Measured on 2026-12-14/15 on the owner's PC (i5-14400: 10 cores, 16 logical CPUs, no discrete GPU). Tool: `tests/bench/Bench-LiveReplay.ps1`. Runtime: whisper-b5454 `whisper-server.exe` with the shipped arguments (`-bs 1 -bo 1 -vm <silero v6.2.0> -nlp`), model Small (`ggml-small.bin`), language mode `taglish`, no vocabulary.

## Result

**Goal 1 is met** on the replay with the chosen defaults (9 threads, pause 600 ms, maximum utterance 8 s, partials every 1.0 s):

```
BENCH goal1-t9 t=9 firstText med 1063 p95 3025 | pauseToCommit med 1402 p95 3890 | <=4s 330/347 | forced 54 med 2461 | flat Δ +86 | late p99 12
GOAL1 PASS
```

| Goal 1 limit | Limit | Measured | Margin |
|---|---|---|---|
| firstTextDelayMs median | ≤ 2000 ms | 1063 ms | 937 ms |
| pauseToCommitMs median (forced=0) | ≤ 2000 ms | 1402 ms | 598 ms |
| pauseToCommitMs p95 (forced=0) | ≤ 4000 ms | 3890 ms | **110 ms (thin)** |
| flat: last 10 min median − first 10 min median | within ±1000 ms | +86 ms (1413 vs 1327) | 914 ms |

Other numbers from that run:
- 1898 s of audio played in 1898.2 s wall clock; server load 0.5 s; `Stop(10000)` drained everything.
- 401 metrics rows: 347 pause commits (forced=0), 54 forced 8 s cuts (median 2461 ms from the cut point). 17 of 347 pause commits took more than 4 s.
- 150 partials skipped over the run; 0 request failures; no failed-segment lines in the transcript.
- Jitter probe (a normal-priority thread sleeping 20 ms): late p99 12 ms over 61,475 wake-ups. That matches Windows' default 15.6 ms timer tick (a 20 ms sleep wakes at the second tick, about 31 ms, so about 11 ms late) and was the same at 6, 8 and 9 threads.

The p95 margin is small. On a real meeting with more overlapping speech the p95 may cross 4 s; the owner's acceptance meeting (spec §6, item 1) is the real judge. No tuning was applied, because the gate passed with the defaults.

## Chosen defaults

| Setting | Value | Changed? |
|---|---|---|
| `$script:LiveThreadsAutoCap` (whisper-server threads when the LiveThreads setting is auto) | **9** | yes, was 8 |
| `LiveOptions.PauseMs` | 600 | no |
| `LiveOptions.MaxUtteranceMs` | 8000 | no |
| `LiveOptions.PartialIntervalMs` | 1000 | no |

On the owner's PC the app computes Threads = min(12, physical cores − 1) = 9, so auto now gives 9 server threads (it gave 8 before). The Task 3 vectors changed with it: `Get-LiveServerThreads 9 0` = 9 and `Get-LiveServerThreads 9 3` = 9.

## Thread benchmark (Step 4)

Three runs each for 6, 8 and 9 threads, interleaved (run 1 at 6, 8, 9, then run 2, then run 3), on two sources:
- **jfk**: `tests/assets/jfk.wav` repeated 6 times (71 s with the 1 s joins);
- **clip**: the first 120 s of the 09:12:28 clip (Taglish meeting audio).

Per run (ms; pauseToCommit uses forced=0 rows only):

| Source | Threads | Run | firstText med | firstText p95 | pauseToCommit med | pauseToCommit p95 | ≤ 4 s | late p99 |
|---|---|---|---|---|---|---|---|---|
| clip | 6 | 1 | 1073 | 2988 | 1618.5 | 5228 | 21/24 | 12.1 |
| clip | 6 | 2 | 1317 | 6496 | 1908 | 6487 | 16/24 | 12.1 |
| clip | 6 | 3 | 1081 | 2998 | 1363.5 | 3489 | 23/24 | 12.1 |
| clip | 8 | 1 | 1126 | 3460 | 1339.5 | 3382 | 24/24 | 12.3 |
| clip | 8 | 2 | 1070 | 3006 | 1349 | 3835 | 23/24 | 12.2 |
| clip | 8 | 3 | 1029 | 1121 | 1188 | 2110 | 24/24 | 12.2 |
| clip | 9 | 1 | 1098 | 3316 | 1420 | 4330 | 21/24 | 12.3 |
| clip | 9 | 2 | 1030 | 2827 | 1255.5 | 4231 | 22/24 | 12.2 |
| clip | 9 | 3 | 1028 | 1215 | 1115.5 | 2162 | 23/24 | 12.2 |
| jfk | 6 | 1 | 1369.5 | 3060 | 2152 | 2586 | 6/6 | 12.2 |
| jfk | 6 | 2 | 1620.5 | 3839 | 2739.5 | 3021 | 6/6 | 12.1 |
| jfk | 6 | 3 | 1325.5 | 3585 | 1929 | 2510 | 6/6 | 12.1 |
| jfk | 8 | 1 | 1351 | 3567 | 2002.5 | 2660 | 6/6 | 12.4 |
| jfk | 8 | 2 | 1317 | 3365 | 2154.5 | 2462 | 6/6 | 12.5 |
| jfk | 8 | 3 | 1134.5 | 3395 | 1992 | 2305 | 6/6 | 12.1 |
| jfk | 9 | 1 | 1635.5 | 3837 | 2448.5 | 3336 | 6/6 | 13.1 |
| jfk | 9 | 2 | 1258.5 | 3306 | 2014 | 2430 | 6/6 | 12.2 |
| jfk | 9 | 3 | 1143 | 3401 | 1890.5 | 2072 | 6/6 | 12.2 |

Medians of the three runs:

| Source | Threads | firstText med | firstText p95 | pauseToCommit med | pauseToCommit p95 | late p99 | partials skipped |
|---|---|---|---|---|---|---|---|
| clip | 6 | 1081 | 2998 | 1618.5 | 5228 | 12.1 | 10 |
| clip | 8 | 1070 | 3006 | 1339.5 | 3382 | 12.2 | 6 |
| clip | 9 | 1030 | 2827 | **1255.5** | 4231 | 12.2 | 5 |
| jfk | 6 | 1369.5 | 3585 | 2152 | 2586 | 12.1 | 10 |
| jfk | 8 | 1317 | 3395 | **2002.5** | 2462 | 12.4 | 10 |
| jfk | 9 | 1258.5 | 3401 | 2014 | 2430 | 12.2 | 10 |

Pick rule (plan Step 4): the highest thread count whose pauseToCommit median is within 5% of the best and whose late p99 is ≤ 50 ms.
- clip: best 1255.5 (9 threads). 8 threads is 6.7% worse and 6 threads is 28.9% worse, so only 9 qualifies.
- jfk: best 2002.5 (8 threads). 9 threads is 0.6% worse, so it qualifies and is the highest.
- late p99 is about 12 ms for every count.
- **Pick: 9.**

Caveats: each source has few rows per run (24 and 6 pause commits), and the run-to-run spread (for example clip p95 2110–4330 ms at 9 threads) is larger than the gap between 8 and 9 threads. The rule was applied as written. jfk is read English with few pauses: every run has 6 forced 8 s cuts and 6 pause commits, and each pause commit follows a long utterance. It is not the Goal 1 source.

## Replay method (Step 5)

- **The masters were unavailable.** The design's replay source (the 2026-12-14 morning master WAV) is no longer on the PC, nor is the afternoon one. The replay uses the surviving 16 kHz mono clips of the morning session instead (controller ruling 12).
- Pieces, in order:
  1. the 09:12:28 clip, whole (09:12:28–09:17:28, 300 s);
  2. the 09:17:58 clip from 270 s on (09:17:28–09:17:58, 30 s);
  3. the 09:31:29 clip, whole (09:26:29–09:31:29, 300 s).
- 1 s of digital silence goes between pieces. The join between pieces 2 and 3 is the **marked gap**: 8.5 minutes of the meeting (09:17:58–09:26:29) are missing there.
- The 10.5-minute list is played 3 times (`-Repeat 3`), also with 1 s of silence between repeats: 1898 s (31.6 min) in all. Repeating the same audio makes the flatness check weaker than a continuous 30-minute meeting would; it still shows that delay does not build up over 31 minutes.
- Audio is served at 1× wall clock from the moment the transcriber starts (the server was already loaded), so there is no start-up backlog.

## Metric definitions and percentile method

- Rows come from the v2 `live-metrics.csv` (11 columns). Note rows (empty `utteranceEndSample`) are skipped.
- firstText uses all rows with `firstTextDelayMs` ≥ 0. pauseToCommit, ≤ 4 s and flat use only rows with `forced=0`. The `forced <f> med <ms>` part is the count and the median `pauseToCommitMs` of forced rows (measured from the cut point); it is not a Goal 1 limit.
- Flat: with ≥ 20 min of audio, the median of rows whose `utteranceEndSample` falls in the last 10 min minus the median of the first 10 min; with less, last third minus first third. Goal 1 needs |flat| ≤ 1000 ms.
- **Percentiles (pinned):** the median of an even count is the mean of the two middle values; p95 and p99 are nearest-rank, `sorted[ceil(p/100 × n) − 1]`. With this method the spec §1 table's p95 values come out as 230.6 s and 96.0 s (the spec's 228 s and 95 s do not reproduce with any standard method).
- Known quirk (Task 2 review note): an end-of-audio flush commit is logged as `forced=0`, with a `pauseToCommitMs` measured from 200 ms before the cut. At most one row per run can be such a flush. Dropping the last row of the Goal 1 run changes flat from +86 to +97 ms, the medians by 1 ms, ≤ 4 s to 329/346, and nothing else.
- `-AnalyzeCsv <live-metrics.csv>` prints the same BENCH line (without the jitter part) and the GOAL1 line for any v2 metrics file, for example a real meeting's (Task 27).
