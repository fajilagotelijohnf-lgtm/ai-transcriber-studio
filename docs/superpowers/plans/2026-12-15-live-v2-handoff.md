# Live v2 hand-off

Plan: `docs/superpowers/plans/2026-12-15-live-v2.md`. Spec: `docs/superpowers/specs/2026-12-15-live-v2-design.md`. Numbers: `docs/superpowers/plans/2026-12-15-live-v2-bench.md`.

## Where it stands

- Every plan task is done, then a whole-branch review, one fix wave and four small targeted waves, each reviewed.
- The final benchmark passes Goal 1:
  - **Taglish master** (17 min, played twice): firstText median 1049 ms; pauseToCommit median 1294 ms, p95 3517 ms; flat −11 ms.
  - **English master** (30 min): also passes.
  - **Real 6-minute recording** on the upgraded install: passes, with no dropped capture.
- The owner's install is upgraded to 1.4.0 with the final build. Small and Medium were kept with unchanged hashes. The owner's settings are unchanged.
- Nothing is pushed.

## Rulings I made

These were made while the plan ran. The full text, with the reason and the cost if wrong, was kept in the run's ledger.

1. Start-error paths call `Exit-RecordStop`. A test checks that a failed start unlocks the Live engine section.
2. Rulings 2 and 3 update earlier tasks' button and layout tests when later tasks move or rename controls.
3. `LiveStore.IsDisposed` is public. Cancelling during Stop disposes the store, and the real path is tested.
4. The banner has an offer mode with a second button. × closes it without declining.
5. Ruling 6 uses `Get-RecoveredJobArgs` for recovered jobs. Ruling 7: the cross-volume mover test forces a copy failure.
6. Test-Layout includes the 640×480 client size.
7. C# in the AudioEngine block is C# 5 with backing fields. The interface blocks only show the shape.
8. Lag is measured as Available (spec §5.2).
9. **Kept the separate state pill and lag pill while recording.** This is a design point for the owner, listed below.
10. Task 5 used the surviving clips. They were superseded in Task 27 by the real masters.
11. Non-ASCII in PowerShell test regexes is built from `[char]0x..`.
12. `Transcriber-UI.ps1` keeps its 12 CR bytes exactly as they were.
13. `partialsSkipped` also counts a partial that was due while a commit was pending (spec §5.1.6).
14. The Finished panel's name and folder stay editable while the final pass runs (spec §5.5).
15. **Owner decision: all user-facing text is English.**
16. A Live tab that scrolls sideways at 960 px and 120 DPI is not acceptable, so the bar labels were shortened.
17. The English sweep (Task 25b) converted every Tagalog string, including the installer and the MCP output.
18. The Live canvas minimum is 714 logical px. The bar is pinned at 664 px and measures 662 px.
19. The language box fits its widest name at every DPI.
20. Stale plan and spec text was corrected, and the lag-caption difference is listed below.
21. The final review ran before Task 27, so the benchmark and the upgrade used the final build.
22. A second targeted wave covered:
    - one window per user;
    - the Finished panel's default folder and wrapped file list;
    - closing during the drain;
    - the Soniox terms link;
    - the notice shown when the typed key cannot be saved.
23. Task 27 used the owner's real masters in place, read-only:
    - Taglish master: Goal 1, played twice for 34 min;
    - English master: the English and long-run check.
24. **Owner decision: Title Case labels and no ellipsis anywhere.** Full sentences stay in sentence case.
25. The installer heading is "Set Up". The live-model suffix is "(Slow on PC)" so it fits the closed box.
26. The committed docs call the masters "Taglish master" and "English master", not by the meeting names.
27. Fixes from the real recording:
    - the mouse wheel no longer changes a closed dropdown; it scrolls Settings instead;
    - feed status lines are in consistent Title Case;
    - device names are cut at a whole word, never inside open brackets, with the full name in a tooltip.

## For the owner

1. **Acceptance:** record a 30+ minute Taglish meeting on Local / Small. Then run:
   ```
   tests\bench\Bench-LiveReplay.ps1 -AnalyzeCsv <session>\live-metrics.csv
   ```
   It passes when it prints `GOAL1 PASS` and the CSV has no `warning shown` note.
2. **Optional:** use your own Soniox key for 5–10 minutes on Cloud, and compare the delay and the accuracy. The pcm_s16le stream has only been tested against a fake server, never with a real key.
3. Save a recording to another folder after it finishes, then use Copy Audio with the last N minutes, a time range, and the selection.
4. Points for your call:
   - **The state pill and lag pill** both show while recording (Ruling 11).
   - **The lag captions differ:** Local reads "Live · 1.8 s" and Cloud reads "0.9 s · ~$0.03".
   - **The 120 DPI bar fit** has about 1–3 px of slack. It looked right at your display by eye.
   - **The p95 margin** is 483 ms on the Taglish replay. The PC was busy during the run, with RingCentral using about 3 CPUs.
5. **Known limits:**
   - Opening the app again while it is open shows "already open" instead of bringing the window forward. Windows does not let the second launch take focus.
   - With the mic on and near-silence, Whisper can write a stray line such as "I'm sorry for the video".
   - A list row for a device name wider than the whole screen is clipped.
6. **Test recordings on the Desktop:** two short recordings from Task 27, `Recording_20261216_052238_*` and `Recording_20261216_052446_*`, are in the save folder. Delete them if you do not want them.
