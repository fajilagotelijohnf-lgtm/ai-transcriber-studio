# Live v2: faster live text, optional cloud engine, new UI, save-after, audio range: design

Status: draft for owner approval (2026-12-15)

Builds on: `docs/superpowers/specs/2026-12-11-realtime-ai-handoff-design.md` (v1.3.0). Everything in that spec stays true unless this document changes it.

Branch: `feature/live-v2`, cut from `feature/realtime-ai-handoff` at 9e9a808. That branch is still waiting for owner acceptance, so this one stacks on it.

Research: `.superpowers/research/2026-12-15-realtime-asr-memo.md` (git-ignored). The findings JSON next to it has the sources.

## 1. Intent

The owner records work meetings held in Tagalog, English and Taglish, and hands the live transcript to an AI agent while the meeting is still going. They tested v1.3.0 in two real meetings on 2026-12-14. The live text was far behind:

| Session | Median commit delay | p95 | Lines ≤ 4 s |
|---|---|---|---|
| Morning, 13 min | 172 s | 228 s | 0 of 147 |
| Afternoon, 29 min | 44 s | 95 s | 32 of 284 |

The main cause: the realtime model was set to Medium. Medium runs slower than real time on the owner's i5-14400 with no discrete GPU, so the backlog grows all meeting. The afternoon session's Language was also set to English, which locked a Taglish meeting to English.

The owner wants:
- live text that appears nearly as fast as speech, "like Claude's voice mode";
- a warning when live falls behind;
- a nicer UI;
- a choice of where each recording is saved, made after it ends;
- a choice of the time range when copying audio.

They asked for top care: "do not make any mistakes. do your best."

## 2. Goals, non-goals, anti-goals

**Goals**
1. **Local live engine (default, free, private).**
   - Median first text ≤ 2.0 s after speech starts.
   - Median commit ≤ 2.0 s after the speaker pauses; p95 ≤ 4 s.
   - Measured with Small on the owner's PC over a 30+ minute meeting.
   - The delay stays flat: the median of the last 10 minutes is within 1 s of the median of the first 10.
2. **A delay warning** that shows during recording whenever live falls behind, with a fix the owner can take right there.
3. **An optional cloud engine (Soniox).**
   - Off by default. It uses a key the owner gets themselves and is billed to their own account.
   - It is the owner's explicit choice each time: it resets to Local at app start, it asks at every Record while selected, and a "Cloud" label shows while recording.
4. **A new main screen**, layout A "Focus", chosen by the owner from mockups:
   - one clean screen with the transcript as the largest element;
   - Record, the timer and a live-delay pill on top;
   - the action bar at the bottom;
   - all setup behind ⚙ Settings.
5. **Save after recording**, option B, chosen by the owner. After Stop, a "Finished" panel inside the app lets the owner:
   - name the meeting;
   - pick a folder (the last-used folder is remembered);
   - move every file of the session there, even while the final pass is still running.
6. **Copy audio with any range**, options A+B+C, all chosen by the owner:
   - (A) a quick menu: last 1/5/10/30 min, Whole Meeting, "Choose a Time Range";
   - (B) a range dialog with a timeline, two handles and from/to times;
   - (C) select lines in the transcript, then "Copy Audio of Selection".
   - The whole meeting always stays one click away.

**Non-goals**
- GPU acceleration: there is no discrete GPU, and research found no worthwhile Vulkan or OpenVINO win on the UHD 730.
- Speaker labels.
- Translation.
- A second cloud provider (Speechmatics can come later behind the same interface).
- Changing the File Transcriber's function. It only gets the new look.

**Anti-goals** (failures even if it "works")
- Audio leaving the PC without the owner having switched cloud on.
- A surprise bill: cloud must never turn itself on and never keep streaming after Stop.
- Losing or corrupting a recording. This includes during the move after save, a crash mid-move, or a full disk.
- Breaking what v1.3.0 does: Copy for AI and MCP byte parity, the live files, snapshots, screen recording, crash recovery and the installer integrity chain.
- The API key showing up in logs, status.json, the MCP output, command lines or the clipboard.

## 3. Constraints (unchanged from v1 unless noted)

- **Platform:** PowerShell 5.1 WinForms plus C# Add-Type blocks on .NET Framework 4.x. No Python, no new runtime.
  - The first Add-Type block must stay the AudioEngine block (mscorlib and System.dll only).
  - Background work stays in C#; the UI polls it with WinForms timers.
  - No scriptblock is ever attached to an event raised off the UI thread.
  - `System.Net.WebSockets.ClientWebSocket` is in System.dll on .NET 4.5+ and Windows 8+, so the cloud client fits in the AudioEngine block.
- **Integrity:** after any change to `resources/Transcriber-UI.ps1`, run Build.ps1.
  - Commit `dependencies.json` (ScriptSha256) together with the script.
  - Never change OriginalScriptSha256.
  - Keep the script's BOM and its line endings.
- **Downloads:** any new download is a pinned catalog entry (https, SHA-256, exact size).
  - The app makes no new runtime downloads.
  - Cloud calls go only to the Soniox endpoint and only when cloud mode is on.
- **Localhost rule:** the v1 rule "only 127.0.0.1" is relaxed for exactly one host, `stt-rt.soniox.com`, over TLS, in cloud mode only. Everything else stays local.
- **Names the smoke tests rely on** (v1 global constraints) must keep working.
  - If the redesign moves a control, the control keeps its variable name.
  - If a name truly has to change, the smoke harnesses and the Layout tests change with it.
- **Version:** 1.4.0, in `dependencies.json` and in the assembly versions.

## 4. Approaches considered

### 4.1 Speed

- **A. Local only, tuned.** Free and private, with a 2-4 s delay (estimated) and weaker Tagalog than Medium.
- **B. Cloud only.** Fastest and best Taglish, but audio leaves the PC, it costs money per minute, and it needs the internet.
- **C. Both: local by default, cloud as an opt-in switch.** **Chosen by the owner.** They first asked why cloud costs money. After the explanation they asked to keep the switch: "nasa discretion naman ng user kung gusto niya i on".

### 4.2 Cloud provider

Research compared:
- Soniox: $0.12/h; Tagalog documented for real time; audio not stored.
- Speechmatics: Tagalog–English bilingual pack; $0.45–0.80/h; real-time support for the pack is unconfirmed.
- Deepgram: Tagalog in multilingual mode is contradictory across sources.
- OpenAI realtime transcription: Tagalog undocumented; 24 kHz base64; $1.02/h.
- Azure: no switching within a sentence.
- AssemblyAI: no Tagalog in streaming.

**Soniox is the builder's pick** (§8). The owner agreed to "go" without naming a provider.

### 4.3 UI, saving and Copy audio

- **UI:** A Focus / B Sidebar / C Dark. **Chosen: A.**
- **Saving:** A Windows Save As at Stop / B "Finished" panel / C choose before Record. **Chosen: B.**
- **Copy audio:** A quick menu / B range dialog / C transcript line selection. **Chosen: all three.**

## 5. Design

### 5.1 Faster local live engine

**Decided by research and the builder; the owner chose the direction.** In order of impact:

1. **Realtime model default and guard.**
   - The Realtime model dropdown lists Small first and labels it "(recommended for live)".
   - Medium and larger stay selectable but carry "(slow for live on this PC)".
   - The first time the owner starts a recording with a realtime model bigger than Small, the app asks once: "Medium is slow for live on this PC. Use Small for live? (Medium still makes the final transcript)", with Yes / No. The answer is remembered.
2. **Language.**
   - The quick language selector on the main bar offers Taglish (default), Tagalog, English and Auto.
   - Taglish sends `language=tl` plus the Taglish prompt, as v1 does.
   - Auto keeps the v1 lock rule, but until it locks it sends `tl` (not `auto`) every other request. This avoids a detection pass on every request.
     - *Builder's call:* detection only on commits, never on partials.
   - English sends `en`.
   - A language saved as English from v1.3.0 is kept as is, but the main bar now shows it, so it can't hide anymore.
3. **Per-request knobs:**
   - `temperature_inc=0`: no fallback re-decodes. Research measured 6.9–11.9 s versus 2.1 s on a looping clip.
   - Partials use `response_format=json`, with no token timestamps. Commits keep `verbose_json`, because the language field is needed.
   - Keep the audio_ctx formula `min(1500, ceil(sec·50)+64)` and greedy decoding.
   - Partials send `vad=false`; commits keep VAD.
4. **Threads.**
   - Raise the whisper-server thread cap from `min(6, Threads)` to `min(8, Threads)`.
   - Make it a setting (Advanced: "Live threads", 4–12).
   - The builder benchmarks 6/8/9 on this PC with jfk.wav and a Taglish clip, then picks the default. It goes down if capture or the UI stutters.
5. **Segmentation.**
   - Maximum utterance goes from 15 s to **8 s**: every partial re-transcribes the whole open utterance, so long ones cost more each tick.
   - The forced cut stays at the lowest-energy 30 ms frame in the last 2 s.
   - The pause to commit stays at 600 ms.
6. **Scheduling.**
   - Keep one request in flight (the server holds one lock).
   - A partial is skipped (not queued) while a commit is pending or the previous request is still running.
   - Commits always go first. This is already mostly true in v1; make it explicit and tested.
7. **Stable vs. changing partial text.**
   - The ongoing line shows the prefix that the last two partials agree on in normal grey.
   - The rest shows in lighter italic.
   - Display only. Copy for AI and MCP keep sending the whole partial text.
8. **Metrics.**
   - `live-metrics.csv` gains these columns, appended so existing readers keep working:
     - `engine`
     - `audioSec`
     - `serverMs`
     - `queueWaitMs`
     - `partialsSkipped`
   - Cloud rows use the same file with `engine=cloud` and `serverMs` empty.
9. **Final pass.**
   - Unchanged: it uses the Final pass model, which stays Medium by default.
   - Add `ggml-large-v3-turbo-q5_0.bin` to the catalog as an optional download for the final pass. It is more accurate than Medium and faster.
   - Pin it to the HF commit, SHA-256 and size from the research memo. The builder re-verifies them when adding it.

### 5.2 Delay warning

- **Pill.** The status pill on the control bar shows the current **lag**, e.g. "Live · 1.8 s" on Local, or "0.9 s · ~$0.03" on Cloud (the engine is named in the pill tooltip; Ruling 19).
  - **Lag** is how far the newest text trails the audio: now − the end sample of the most recent audio that has produced text, from a partial or a commit.
    - Lag is 0 when no speech is pending: no open utterance and an empty commit queue. Silence never raises it.
  - Lag is not v1's `delaySeconds`. That is the age of the oldest uncommitted sample, which grows during any long sentence even when the engine is healthy.
  - status.json gains `lagSeconds`. `delaySeconds` keeps its v1 meaning for MCP compatibility.
  - The pill, the banner and the thresholds below all use lag.
  - Green below 5 s.
  - Amber at 5–15 s.
  - Red above 15 s.
- **Warning banner.** It appears under the control bar when lag stays above 15 s for 20 s in a row:
  - If the realtime model is bigger than Small: "Live is falling behind (X s). The model is too heavy for this PC." with the button **[Switch to Small now]**.
    - Clicking it restarts whisper-server with Small, using the v1 restart path.
    - Mid-recording, no audio is lost. The master WAV and the ring buffer keep running, and the backlog is transcribed by the new server.
  - If it is already Small and cloud has a key: "Live is falling behind (X s). You can use Cloud (paid) for the next recording." with **[Open Settings]**. It never switches cloud on by itself.
    - The engine never changes from Local to Cloud mid-recording. While recording, the Live engine section of Settings is read-only and labelled "Can be changed after recording".
    - The only mid-recording engine change is Cloud → Local fallback (§5.3).
    - "Switch to Small now" is a deliberate restart. It does not use up v1's single automatic restart after a server death.
  - Otherwise: "Live is falling behind (X s). Close other heavy apps, or lower Live threads."
- **Hiding the banner.** It hides when the delay has been below 5 s for 10 s, or when the owner clicks ×. After ×, it stays hidden for 5 minutes unless the delay gets worse by another 15 s.
- **Logging.** A "warning shown" note goes into live-metrics.csv (a `note` column) so it shows up in later analysis.

### 5.3 Optional cloud engine (Soniox)

- **Settings → Live engine:**
  - **Local (free, on this PC)**, the default.
  - **Cloud – Soniox (paid, faster)**.
- **Turning cloud on** requires an API key. A field with Show/Hide and a **[Test]** button that tests the key opens a short stream. The first time it is enabled, a notice must be accepted:
  - the audio of the meeting goes to Soniox over the internet;
  - it costs about $0.12 per hour, billed to the owner's Soniox account;
  - ask the participants' permission;
  - Soniox says real-time audio is not stored or used for training (with a link to their terms).
- **Cloud never stays on by itself (owner's decision, 2b + 2c).**
  - The engine choice resets to **Local** every time the app starts. The key stays saved; only the choice resets.
  - While Cloud is selected, every press of Record first asks: "Use Cloud for this recording? It is paid (about $0.12 per hour) and the meeting audio leaves this PC." The choices are **[Yes, Cloud]**, **[Local instead]** and **[Cancel]**.
    - **Local instead** records with the local engine and leaves the setting on Cloud.
    - **Cancel** doesn't start the recording.
  - The Record button is the only path that starts a recording (Ctrl+Alt+C is Copy for AI). Any future start path must go through the same prompt.
  - Test harnesses can answer the prompts (cloud, close, startup recovery, Small suggestion) through a test hook, so the hidden smoke runs never block on a modal.
- **Key storage.**
  - DPAPI `ProtectedData.Protect(…, CurrentUser)` in `%LOCALAPPDATA%\AITranscriberStudio\cloud-key.bin`. ProtectedData is in System.Security.dll, so this code lives in the second Add-Type block or a small helper, not the AudioEngine block.
  - The key is never written to settings.json, logs, status.json, metrics, the MCP output, any command line or the clipboard.
  - The key field is masked by default.
  - A **[Delete key]** button deletes the key.
- **Streaming (C#, AudioEngine block, own thread).**
  - `ClientWebSocket` to `wss://stt-rt.soniox.com/transcribe-websocket`, with the `Authorization: Bearer` header. The header is required from 2027-01-15, so send only the header.
  - The start message: model `stt-rt-v6` or the current one, language hints `["tl","en"]`, and endpoint detection on with `max_endpoint_delay_ms=500`. Builder: verify the exact `audio_format` value for 16 kHz mono PCM16 LE, and the finalize message, against the current Soniox docs.
  - Audio: the same 16 kHz mono PCM16 the app already records (no resampling), sent in binary frames of about 100 ms, read from the same `ILiveAudio` the local engine uses.
  - Tokens:
    - Non-final tokens feed `LiveStore.SetPartial`.
    - At an endpoint, the final tokens since the last endpoint become one committed line via `LiveStore.Commit`. Its wall clock comes from the start time of the first token, so lines line up with the master WAV exactly as local lines do.
    - The language each token reports feeds the language label.
  - At Stop: send finalize, wait up to 10 s for the last finals (the same drain limit as v1), then close.
  - The socket is never left open after Stop, app close or a crash. The kill-on-close job object doesn't cover sockets, so the process exit closes it, and a watchdog closes it if no audio was sent for 30 s.
- **Connection loss (fallback).** Cloud falls back to the local whisper-server engine, not v1's whisper-cli chunk fallback. The local engine starts at the first sample that is not yet final, so the segmenter and transcriber need a start-sample offset.
  - On a dropped connection or an error, reconnect with backoff (1 s, 2 s, 5 s), resuming from the first sample that is not yet final. The ring buffer is at least 120 s, and the master WAV covers anything older.
  - After 3 failed reconnects, or 20 s without a connection, switch to the local engine for the rest of the meeting, using the existing fallback path. Show "Cloud: connection lost — switched to Local".
  - Recording itself never depends on the network.
- **Cost display.** While cloud is recording, the pill shows "0.9 s · ~$0.03" (Ruling 19: no engine word; the pill tooltip says "Cloud (Soniox): transcript lag and running cost estimate"). After Stop, the Finished panel shows the estimated cost of the session. The estimate is the streamed seconds × $0.12 / 3600, labelled "(estimate)".
- **Engine abstraction.** Local and cloud both implement one interface (start, stop/drain, delay, failures, partial/commit into `LiveStore`), so the UI, Copy for AI, MCP and metrics don't care which engine is running.
- **Testing without a key.** Unit tests run against a fake WebSocket server in-process (`HttpListener` with `AcceptWebSocketAsync`, System.dll):
  - token streams with endpoints;
  - a mid-stream disconnect and resume;
  - an auth error;
  - a slow server;
  - Stop drain.

  A real-key test is an owner acceptance step (§6), not an automated test.

### 5.4 New main screen (layout A, "Focus")

The owner picked mockup A. Light theme, as today.

- **Header** (one row):
  - logo and "AI Transcriber Studio" on the left;
  - Live / File tabs;
  - **Connect AI agent**;
  - **⚙ Settings** on the right.
- **Control bar:**
  - a large round-cornered **Record** button: red "● Record", which turns into "■ Stop" (and "■ Finish" when capture stopped); one word each so the control bar fits a narrow window (Ruling 19), with the long meaning in the tooltip ("Start recording", "Stop and build the final transcript", "Capture stopped: finish the recording");
  - the timer in large digits;
  - the status pill (§5.2);
  - on the right, a compact source summary ("🎙 Mic · 🔊 Speakers") with live level dots, and the **quick language selector**.
  - The Snapshots and screen-record status shows here as small icons when they are on.
- **Banner area** for the §5.2 warning and other notes. It replaces the toasts that cover content today.
- **Transcript** (it fills the rest):
  - a white rounded panel with timestamped lines; the timestamps are muted grey;
  - the ongoing line follows the §5.1.7 styling;
  - it auto-scrolls while at the bottom; scrolling up pauses that and shows "↓ New lines";
  - it supports selecting lines (for §5.6 C);
  - it keeps the `$txtLiveFeed` name; the control type may change (RichTextBox or owner-drawn list).
- **Action bar:**
  - **Copy for AI ▾** (the v1 menu: Whole meeting / Last 5 min / Last 15 min, plus Ctrl+Alt+C);
  - **Copy audio ▾** (§5.6);
  - **📷 Snapshot**.
- **⚙ Settings** opens a panel that slides over the right side of the window, or a modal dialog if sliding proves fragile in WinForms. The builder chooses. It has these sections:
  - **Audio:** Speakers and Mic with checkboxes, device lists, meters and Refresh.
  - **Live engine:** Local / Cloud (§5.3); Realtime model; Live threads.
  - **Final transcript:** Final pass model.
  - **Language and vocabulary:** default language and vocabulary.
  - **Capture:** Snapshots and their target; screen recording.
  - **Saving:** the default folder where recordings are written during the meeting.
  - **Models:** opens the existing Download / Manage Models.
- **File Transcriber tab:** the same header, cards and colours, with the same function as today.
- **Scaling and size.** Everything scales with system DPI (100–200%) and the minimum window size (640×480 today). Nothing may be clipped. The Layout tests are extended for the new controls and DPIs.
- **Mockup reference:** `.superpowers/brainstorm/1009-1797314805/content/layout.html`, card A. It shows the arrangement, not exact pixels.

### 5.5 Save after recording ("Finished" panel, option B)

- **During recording, nothing changes:** files are written to the default folder from Settings, with v1 names, so crash recovery and MCP keep working.
- **After Stop**, the transcript area shrinks and the **Finished** panel appears above it:
  - "✓ Recording Finished · 42:10", plus the final-pass progress ("Making the Final Transcript 63%", or "✓ Final Transcript Ready");
  - the cloud cost estimate if cloud was used;
  - **Name:** prefilled "Meeting 2026-12-15 10-15" (start date and time), editable;
  - **Save To:** the last folder used (the default folder the first time) with **[Change]**, which opens a FolderBrowserDialog;
  - the list of files that will move: Audio (.wav), Final Transcript (.txt), Live Notes (transcript.md + Status + Metrics), Snapshots, Screen Recording (.mp4) if any;
  - **[Save Here]**, **[Open Folder]** and **[New Recording]** (**[Hide]** while a recording runs).
- **What "Save Here" does:**
  - **Target names:**
    - `<folder>\<name>.wav`
    - `<folder>\<name> - Transcript.txt`
    - `<folder>\<name> - Screen.mp4`
    - `<folder>\<name> - Live\` (the session folder: transcript.md, status.json, live-metrics.csv, snapshots\, audio clips)
  - The name is sanitized: invalid filename characters are replaced, trailing dots and spaces trimmed, Windows reserved names avoided, and the path length checked against the folder.
  - If a target exists, add " (2)", " (3)" and so on to the whole set; never overwrite.
  - If the final pass is still running, the move waits for it to finish. The panel shows "Will save after the final transcript". The owner can type the name and choose the folder while the final pass runs; the panel stays usable during it.
  - The move also waits for the screen-recording mux to finish.
  - **New recording during the final pass:** allowed (owner: back-to-back meetings happen). See §5.7.
  - **App closed with a save pending:** the pending save goes into a `pending-save.json` next to the settings. The next app start completes it, after any move journal (below). The final pass itself is cancelled on close, as in v1.
  - **Files that move with the set:** the `.json` and `.transcription.log` that sit next to the final transcript, plus any leftover `.mkv`.
  - **Same volume:** `File.Move` / `Directory.Move`.
  - **Different volume** (e.g. Desktop on OneDrive → D:):
    - copy each file to a temp name in the target, verify the size and SHA-256, rename into place, then delete the source;
    - delete a source file only after its copy is verified;
    - on any failure, stop, keep the sources, delete only the partial copies made by this operation, and show what happened.
  - **After the move:**
    - rewrite status.json so `masterWav`, `finalTranscript`, `transcriptPath` and `latestSnapshot` point to the new paths;
    - update the MCP pointer `current-session.json` to the new session folder, but only if it still points to the moved session;
    - `LiveSession.MasterWavPath` (C#) and its PowerShell twin learn the new pairing `<name> - Live` ↔ `<name>.wav`, alongside v1's `Recording_<stamp>_live` ↔ `Recording_<stamp>.wav`. The `masterWav` path in status.json is preferred when it lies in the session's parent folder;
    - the final transcript header's file references are updated if it has any;
    - the app's own `$script:masterWav` and the other state follow.
  - **Interruption:** a move interrupted by a crash or power loss must leave every file in either its old or its new place, never neither. The builder writes a small move journal (`.move.json` in the target) that the next app start completes or rolls back.
  - **Copy audio and Copy for AI** still work after the move (they use the new paths).
  - **The last folder is remembered** in settings (`LastSaveFolder`). The default folder in Settings is unchanged.
- **If the owner never presses Save here,** the files stay where v1 put them. Nothing is lost.
- **Errors** — the folder no longer exists, access denied, disk full, file in use (e.g. the .wav open in a player) — show a plain message and leave everything where it was.

### 5.6 Copy audio with a range (A+B+C)

Copy audio works on the current session: while recording, and after Stop until a new recording starts. "Whole meeting" is always offered.

- **A. Quick menu** on the Copy Audio ▾ button:
  - Last 1 min / 5 min / 10 min / 30 min;
  - Whole Meeting;
  - Choose a Time Range
  - The button face remembers the last quick choice, like the Copy for AI button.
- **B. Range dialog** ("Choose a Time Range"):
  - a timeline bar for the whole recording (start to now, or to end) with two draggable handles;
  - **From** and **To** time fields (HH:mm:ss, wall clock as shown in the transcript), kept in sync with the handles;
  - the duration;
  - a preview of the first and last transcript lines inside the range;
  - **[Whole meeting]** and **[Copy]**.
  - While recording, the end handle can be "now", which follows the live end.
  - Invalid ranges (start ≥ end, or outside the recording) disable Copy and show why.
- **C. Line selection** in the transcript:
  - select one or more lines (click, Shift+click, drag);
  - a small floating bar and the right-click menu offer **Copy audio of selection (N lines)** and **Copy text**;
  - the audio range runs from the first selected line's start to the last selected line's end, using the same sample mapping as v1;
  - the end of a line is the start of the next line, or the line's own end if known.
  - Copy text copies the selected lines in the same `[HH:mm:ss] text` format as Copy for AI.
- **Mechanics (all three):**
  - one function takes a sample range `[from, to)` and writes `audio_<HHmmss>-<HHmmss>_<stamp>.wav` into the session folder;
  - whole-meeting and last-N clips keep their v1 names;
  - it puts the file on the clipboard as a file drop, as v1 does;
  - writing runs on a C# worker thread, not the UI thread (this fixes the parked v1 concurrency-6), with a small progress note for long ranges;
  - it uses CreateNew with the next free `_N` on a name collision, and deletes only its own file on failure (consistent with the v1 follow-up 33);
  - a "Clipboard busy" error is retried 3 times over about 300 ms before it is reported.
- **Copy for AI** keeps its v1 menu. The line selection's "Copy text" covers the "exact part" case for text.

### 5.7 Final pass in the background, paused while recording

The owner sometimes has back-to-back meetings, so Stop must never block the next Record.

- **Background jobs.** The final pass becomes a background job tied to its own session. It runs the same steps as v1:
  - ffmpeg conversion if needed;
  - whisper-cli with the Final pass model and the language the live session locked;
  - formatting and saving `<…>_Transcript.txt`;
  - `LiveStore.Finish` with the final path.
- **Per-job state.** Each job carries its own copy of everything v1 read from globals: the session folder, the master WAV, the store, the model, the language, the vocabulary, the note and the output names. Nothing it needs comes from `$script:` state that a new recording overwrites.
  - The UI follows jobs with a WinForms timer that polls C#-side state.
  - No scriptblock is ever attached to a Process event.
- **Queue.** Jobs run one at a time, oldest first: A's final pass, then B's, and so on.
- **Paused while recording.**
  - When a recording starts, the running final-pass process tree (ffmpeg or whisper-cli) is **suspended** (NtSuspendProcess on each process in the job).
  - When the recording's own live drain ends, it is resumed.
  - So live always has the CPU to itself, which protects Goal 1.
  - The suspended processes stay inside the kill-on-close job object, so closing the app still ends them.
- **UI.**
  - The Finished panel of the earlier meeting stays reachable as a small "Finished Meetings" list: a chip beside the tabs with a count. Each entry shows its state: "Paused While Recording", "Working 63%", or "✓ Ready".
  - Each entry has its own name, folder and Save here (§5.5); the save waits for that job.
  - The list keeps finished entries until the app closes. Entries with a pending save persist through `pending-save.json`.
- **App close with jobs queued or paused.**
  - The app asks: "A final transcript is still being made (N). Close anyway? The audio and live notes are saved; the final transcript will not finish."
  - **Close:** the v1 behaviour. Jobs are cancelled, and `LiveStore.Finish(null, note)` runs for each, so status.json and MCP say there is no final transcript.
  - **Keep open:** returns to the app.
  - Pending saves still complete on the next start.
- **Crash recovery.** As v1: the master WAV and the live files survive. A job that never finished leaves status.json `finished=false` with the stale rule (v1 follow-up 32), so MCP says the recording stopped unexpectedly.
  - *Builder's call:* on the next start, offer "Make the final transcript for <name>?" (Yes / No) for sessions whose WAV exists but whose final transcript does not.
- **MCP and Copy for AI.** Unchanged per session. The pointer `current-session.json` always follows the newest recording, as in v1. An earlier meeting's final pass finishing later must not move the pointer back.
- **Tests.**
  - Two sessions back to back: A's job is suspended at B's Record, resumes after B's drain, and A then B finish with correct files and status.
  - Close with a paused job: the processes end and status is correct.
  - A pending save across a restart.
  - The pointer is never moved back by an older job.
  - Suspend and resume use real child processes (a test exe that counts ticks).

## 6. Testing and acceptance

- **Automated** (all existing suites stay green; new tests are added in the same suites):
  - **LiveEngine:**
    - request knobs (temperature_inc, response_format, vad, language);
    - 8 s forced cut;
    - partial skip while busy;
    - commit priority;
    - stable-prefix computation;
    - new metrics columns;
    - delay-warning state machine (thresholds and timing, hide rules).
  - **Cloud:** a fake WebSocket server covering:
    - partials and endpoint commits with the correct wall clock;
    - language label;
    - disconnect and resume without duplicate or lost lines;
    - auth failure message;
    - fallback to local after 3 failures;
    - Stop drain and close;
    - the key never appearing in any written file (scan the session folder, settings, logs);
    - the DPAPI round-trip.
  - **Save-after:**
    - same-volume and cross-volume moves (a second temp folder, faked as a different volume through an injectable "same volume?" check);
    - name sanitization and collisions;
    - a move waiting for the final pass;
    - a crash mid-move with journal recovery (both directions);
    - status.json and pointer rewrites;
    - MCP `get_live_transcript` / `get_audio_clip` working after a move;
    - a file in use;
    - disk full (simulated).
  - **Copy audio:**
    - range → samples mapping for A, B and C;
    - while recording and after Stop;
    - names;
    - collisions;
    - the worker thread does not block the UI (a timer keeps ticking);
    - the clipboard retry.
  - **Layout:**
    - the new main screen at 100/125/150/200% DPI and minimum size, with no clipping or overlap;
    - the Settings panel;
    - the Finished panel;
    - the range dialog.
  - **Smoke tests:**
    - Run-Smoke and Run-Recording-Smoke updated to the new UI and still passing;
    - InstallerTests with 1.4.0 and the turbo catalog entry.
- **Speed first (a gate before the UI work):** build §5.1 first, then benchmark it.
  - If the replay misses Goal 1, the builder may tune within these bounds and re-measure:
    - pause to commit 500–600 ms;
    - maximum utterance 6–8 s;
    - partial cadence 0.7–1.0 s;
    - live threads.
  - If it still misses, carry on with the rest of the work and report the measured numbers plainly to the owner.
  - No new catalog model is added for this.
- **On the owner's PC** (the builder does this before handing over):
  - the thread benchmark;
  - a 10-minute replay of the owner's own 2026-12-14 morning recording (`Recording_20261214_091054_…wav`) through the live engine with Small, reporting first-text and commit medians and p95.
  - This is the closest stand-in for a live meeting the builder can run. The audio stays on the owner's PC.
- **Owner acceptance:**
  1. A 30+ minute Taglish meeting on Local / Small. Pass when it meets Goal 1 and the warning never fires.
  2. Optional: the owner creates a Soniox account and key, then runs 5–10 minutes on Cloud and compares delay and accuracy.
  3. Save-after to another folder, and Copy audio with each of A, B and C.

## 7. Decided by the owner

- Local by default, plus a cloud switch the user turns on ("nasa discretion naman ng user").
- Main screen layout A (Focus).
- Save after recording: B ("Finished" panel).
- Copy audio: A + B + C, always with a whole-meeting option.
- Add the delay warning.
- Back-to-back meetings happen: a new recording must be possible while the previous final pass runs (§5.7).
- Cloud: resets to Local at every app start, and asks at every Record while selected (§5.3, "2b and 2c").
- **2026-12-15: all UI text is English** (progress.md Rulings 17 and 20). Buttons, labels, prompts, banners, toasts, menus, tooltips, error and status text, file-name prefixes, the MCP tool output and the Copy for AI text are plain English; the literals in this document are the English ones. Not affected: the transcript itself (speech) and the speech-language option "Taglish (Tagalog + English)". Sessions recorded before the change end transcript.md with the old marker "--- tapos na ang recording ---"; the app and the MCP server still read it, and new sessions write "--- recording finished ---".
- **2026-12-15: the Live tab must not scroll sideways in a 960 px window at 125%** (Ruling 19). The control bar uses one-word Record faces (Record / Stop / Finish, long meaning in the tooltip) and a Cloud lag caption without the engine word. The state pill shows one word (Idle, Recording, Loading, Stopped, Finalizing, Complete, Failed, Cancelled; Title Case since Ruling 28); its tooltip gives the long meaning, and while finalizing the progress ("Making the Final Transcript 63%", also shown in the Finished panel). The bar fits about 660 logical px, so the Live canvas (about 675) fits a 960 px window at 125% even with the vertical scroll bar the Finished panel brings after Stop.
- **2026-12-15: wording (Ruling 28).** (1) No ellipsis anywhere in what the user sees: no "..." and no "…" in buttons, menu and dropdown items, progress and status text ("Writing Audio 63%", "Making the Final Transcript 63%"), and no text cut to fit with an ellipsis (no AutoEllipsis). Text must fit: it wraps (the banner and note rows and the Finished panel progress grow), the layout makes room (the Finished panel title and cost, the installer's Best For column), or the wording is shorter. Text of unknown length (a window title, a meeting name, an error, a transcript line in the range dialog) is cut at a word boundary with no glyph, and the whole text is in a tooltip (an error box says "The full error is in app.log."). (2) Label-style text is in Title Case: buttons, menu and dropdown items, tabs, headings, section titles, field labels (no longer painted in capitals), check boxes and radio buttons, column headers, pills and their captions, status fragments, dialog and prompt titles, toast fragments, placeholders and the installer's labels, buttons, headers and model guidance. Full sentences stay in sentence case with their punctuation. Title Case here: every word capitalized except a, an, the; and, but, or, nor, so, yet; and prepositions of four letters or fewer (as, at, by, for, from, in, into, of, off, on, onto, out, over, per, to, up, via, with) unless first or last; both parts of a hyphenated word ("Built-In", "Auto-Detecting"); units, codes, file names, keys, versions and product names keep their form ("min", "dB", "FFmpeg", "transcript.md", "Ctrl+Alt+C"). Examples: "Start Recording", "Copy for AI (Whole Meeting)", "Copy Audio of Selection (2 Lines)", "Choose a Time Range", "Finished Meetings (2)", "Save To:", "Language and Vocabulary", "Local (Free, on This PC)", "Set Up AI Transcriber Studio" (Ruling 29: "up" is a verb particle, so it is capitalised). Not affected: the transcript, app.log, the MCP tool output and the Copy for AI text (byte-identical to the MCP output), files and folders on disk, and settings keys. The Finished panel, Copy audio and state pill literals above are updated; where another literal in this document still reads the old way, the wording in the app follows this decision.

## 8. Builder's calls in this document (the owner can override)

1. The cloud provider is Soniox (cheapest, Tagalog documented for real time, audio not stored). Speechmatics can be added later.
2. Taglish is the default language on the main bar. Auto no longer sends `auto` on every request.
3. A one-time prompt suggests Small when the realtime model is bigger.
4. Maximum utterance goes to 8 s (spec v1 said 15 s).
5. The warning thresholds: amber at 5 s, banner after 20 s above 15 s, hide after 10 s below 5 s.
6. Large-v3-turbo q5_0 becomes an optional final-pass model in the catalog.
7. The save-after naming scheme, and moving the session folder along with the recording.
8. Copy text in the line selection.
9. The version is 1.4.0, on a new branch stacked on the unaccepted v1.3.0 branch.

## 9. Left to the builder

- The exact colours, spacing and fonts of the Focus layout, within the mockup's spirit and the current palette.
- Whether Settings slides in or is a dialog.
- The transcript control type.
- The thread default after the benchmark.
- The exact Soniox message formats (verify against the docs).
- The internal engine interface shape.
- The move-journal format.
- Splitting the work into tasks and commits.
