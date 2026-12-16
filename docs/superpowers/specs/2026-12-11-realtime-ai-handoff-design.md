# Realtime transcript and AI handoff: design

Date: 2026-12-11. Status: draft, waiting for the owner's approval.
Target release: v1.3.0.

## 1. Intent

The owner uses AI Transcriber Studio during live meetings, which are often in Taglish. Today the "live" feed lags 5–10 s, drops audio when Whisper falls behind, and switches between English and Tagalog from chunk to chunk. Nothing can leave the app until the meeting ends.

What the owner wants:

- **Truly realtime text.** Words appear on screen about 1–3 s after someone says them, in the right language.
- **Hand off mid-meeting.** While the meeting is still going, one action passes what has happened so far to any AI agent (Claude, Codex, ChatGPT, others) for analysis.
- **Visual context.** The AI also gets what is on screen (slides, shared screen), not only the words.

## 2. Goals, non-goals, anti-goals

**Goals**

1. Live text with about 1–3 s delay on a mid-range CPU (owner's PC: i5-14400, 10C/16T) using the `small` multilingual model.
   - A gray "ongoing" line updates while a person is still talking.
   - The line becomes final when they pause.
2. No audio lost from the live feed, and no duplicated words at chunk boundaries.
3. Stable language. Detect once and lock it, show it, and let the owner change it at any time. A "Taglish" option keeps mixed Tagalog/English without translating either part.
4. **Copy for AI** (button plus global hotkey) with ranges: whole meeting, last 5 min, last 15 min.
   - The copy includes everything up to the click, including the ongoing line, marked `(ongoing — maaaring magbago)`.
   - It starts with a short header giving time, language, model, and a note that this is live ASR and may contain errors.
5. **Live files** that any agent can read while recording: the transcript, the session status, and snapshots.
6. **MCP server** (`AITranscriber.exe --mcp`) so Claude Code, Codex, and other MCP clients can pull the live transcript, the latest snapshot, and an audio clip without copy and paste.
7. **Snapshots** of a chosen window (e.g. Zoom or Teams) or monitor, taken on demand and automatically when the picture changes. The latest one goes into Copy for AI and MCP.
8. **Optional screen recording** (off by default). A low-fps video is saved next to the audio and muxed with it after Stop.
9. The existing final pass (accurate full transcript after Stop) still works. It now uses the locked language instead of `auto`.

**Non-goals (this release)**

- A video preview inside the app window.
- Speaker diarization. Labelling "me" (mic) vs "them" (system) is a possible later step.
- A GPU build of Whisper. Cloud ASR.
- Sending anything to an AI automatically. The owner always triggers the handoff.
- Live transcription in the File Transcriber tab.

**Anti-goals (failure even if it "works")**

- Live transcription that can stall or crash **the recording**. The master WAV must survive any engine failure.
- Anything that listens beyond localhost or sends meeting data off the PC.
- Making the final transcript worse than today.
- Live work that makes audio capture glitch. Capture keeps priority, and the live feed may lag instead.
- A screen recording that silently eats so much CPU that live text falls minutes behind without telling the owner.

## 3. Constraints from the existing code

The detailed survey is in the session notes. These are the points that bind the design:

- **Runtime.** The UI is PowerShell 5.1 + WinForms (STA), with one big `Add-Type` C# block (`namespace AudioEngine`, C# 5, .NET Framework 4.x) at `resources/Transcriber-UI.ps1:87`.
  - Process events must **never** call PowerShell scriptblocks (crash history, lines 20–37). Background work goes in C# threads, and the UI polls it with timers.
- **Integrity chain.** `ScriptSha256` in `dependencies.json` is checked at build, install, and launch.
  - Every script change needs `Build.ps1`, then reinstall.
  - Keep `OriginalScriptSha256` unchanged. Keep `.gitattributes -text` byte semantics.
  - Bump the version in `dependencies.json` and in `src/Program.cs` together.
- **Installer allow-lists.** These are exact. Adding `whisper-server.exe` and a VAD model touches:
  - `InstallEngine.cs:128, 165, 169, 203` (extract filter, exe filter, RuntimeVerified, RuntimeName)
  - `PublicationTransaction.Allowed`
  - `WindowsIntegration.KnownOwned` (uninstall refuses unknown files)
  - the RuntimeVersion suffix (bump it so existing installs fetch the new files)
  - `RuntimeManifest.EnsureUtf8` (apply to the new exe)
  - `NativeRuntime.Check`
  - `Catalog` (new `[DataMember]`)
  - `THIRD-PARTY-NOTICES.md`
  - The model catalog's "exactly 9 models" rule must not be broken, so the VAD model is a **separate artifact**, not a model.
- **Pinned downloads.** Every download is pinned: https, SHA256, and an **exact** byte size.
- **Tests that pin names and structure.**
  - Smoke harnesses use `$btnRecord`, `$txtLiveFeed`, `$script:chunkWav`, `$script:chunkBusy`, `$script:chunkRunner`, `$pillLive`, and the stop/finalize flow.
  - `Test-AudioCore.ps1` / `Test-CaptureFailure.ps1` compile the **first** `Add-Type -TypeDefinition` block standalone and use reflection on CoreAudio and ProcRunner members.
  - `Test-Layout.ps1` slices the layout section between literal markers.
  - `Test-AppCore.ps1` requires the literal `'-protocol_whitelist', 'file,pipe'`.
- **Facts the design relies on.**
  - whisper.cpp b5454 = v1.9.5. Silero VAD is supported in whisper-cli and whisper-server.
  - The b5454 `whisper-bin-x64.zip` contains `whisper-server.exe`; today the installer discards it.
  - FFmpeg 9.0.2 has ddagrab, gfxcapture, gdigrab, and h264_qsv/nvenc/amf/mf/libx264.
- **Measured on the owner's PC.** Per 8 s chunk: small + `-l auto` = 7.9 s; small + `-l tl` = 4.5–7.1 s; small + `-l tl -ac 512` encode = 1.2–1.4 s (plus 0.6–1.5 s model load, which a resident server removes). Medium can't run live on this CPU.

## 4. Approaches considered

| | Approach | Trade-off | Verdict |
|---|---|---|---|
| **A** | **Resident `whisper-server.exe`** on 127.0.0.1. The C# capture thread posts each utterance (and periodic partials) over HTTP. Silero VAD runs per request. | Model loads once, giving ~1–3 s latency. Language detection is in the response. Runs in a **separate process**, so an engine crash never touches the recording. Cost: installer allow-list changes, a new pinned VAD artifact, and a localhost port. | **Picked** (owner agreed) |
| B | P/Invoke `whisper.dll` in-process from the Add-Type block. | Lowest latency and no new files. But a struct-marshalling mistake against b5454's `whisper_full_params` crashes the whole app **including the recording**, and every Whisper upgrade risks it again. | Rejected: violates the first anti-goal |
| C | Keep `whisper-cli` per chunk, but lock the language, cut on pauses, and fix drops and dedup. | Smallest change, no installer work. But it still reloads the model per chunk (~3–5 s delay floor), too slow for gray partial updates. | Rejected as the main path. The existing per-chunk path stays only as an automatic **fallback** (see §5.10). |

## 5. Design

### 5.1 Installer: ship `whisper-server.exe` and the Silero VAD model

- Keep `whisper-server.exe` from the existing pinned b5454 zip. It needs no SDL2; confirm its DLL imports are already shipped.
  - Add it to every allow-list in §3.
  - Apply the UTF-8 manifest patch.
  - Extend `NativeRuntime.Check` to require `whisper-server.exe --help` to exit 0 and mention `--vad`.
- Add a new catalog artifact `Vad`: `ggml-silero-v6.2.0.bin` from `huggingface.co/ggml-org/whisper-vad`.
  - Pin it to a commit revision, with SHA256 and exact byte size. The builder fetches these once and records them.
  - Install it next to the models. The UI already hides `silero|vad` files from model lists (`Transcriber-UI.ps1:1691`).
- Bump the RuntimeVersion suffix (e.g. `utf8-manifest-v2`) so existing installs pick up the new files on reinstall.
- Add Silero VAD (MIT) to `THIRD-PARTY-NOTICES.md`.
- Update installer tests and fixtures for the new file list.

### 5.2 Live engine lifecycle (UI + C#)

- **On Start Recording**, after capture has started successfully, launch `whisper-server.exe` through `ProcRunner`:
  - `-m <live model> --host 127.0.0.1 --port <free port> -t <min(6, cores-1)> -bs 1 -bo 1`
  - `-vm <vad model>`, plus the flags needed so that VAD and `verbose_json` work per request.
  - Find a free port by binding a `TcpListener` on port 0, reading the port, and releasing it.
  - Poll readiness for up to ~15 s, then mark the engine ready.
- Capture never waits for the engine. Until the engine is ready, the pill shows "LOADING MODEL" and audio keeps accumulating, so nothing is lost and the backlog gets transcribed.
- **Whisper version.** The first build step checks that b5454's `whisper-server` accepts `language`, `audio_ctx` and `vad` **per request** and returns `language` in `verbose_json`.
  - If any of these is missing, the builder may bump the pin to the current release (v1.9.6 / b5907): new URL, hash, exact size, Id, RuntimeVersion and notices.
  - Proof that the final pass is no worse: run the final pass with the old and new build on the same set of samples (the upstream JFK sample plus at least two real Taglish recordings from the owner, 5 min or more each). Show that the transcripts are the same or better, compared by eye with word-level diffs. The test suite must also stay green.
- **On Stop** (see the Stop sequence in §5.3), **on app close, or if the server dies:** kill the server (it is in `$script:childProcs`, so `Stop-Children` covers it).
  - If it dies mid-meeting, restart it once.
  - If it dies again, switch to the fallback (§5.10) and show it in the stream-info label.
- The server is bound to 127.0.0.1 only.

### 5.3 Streaming algorithm (new C# class in the AudioEngine block, its own background thread)

**Audio source**

- Add a **non-destructive** reader over the existing ring buffer: `ReadSince(ref long cursor, ...)`, taken under `_tailLock`.
- Do not use `ExportRecentChunk`, which is kept for the fallback.
- Grow the ring from 90 s to at least 120 s, so that a 30 s backlog plus a 15 s utterance still fits.

**Pause detection**

- Use an energy-based detector on 30 ms frames of 16 kHz mono audio, with an adaptive noise floor.
- Silero (server-side) is the second line of defence against hallucinations in silence.

**Utterance loop**

1. When speech starts, open an utterance.
2. While it is open, about every 1 s (only if no request is in flight), send the utterance audio so far (≤ 15 s). The response is the **partial** (gray line).
3. **Commit** when there is a pause of ≥ 600 ms, or when the utterance reaches 15 s.
   - On a forced 15 s cut, cut at the lowest-energy frame within the last 2 s.
   - On commit, send the final decode of exactly that utterance. Its text becomes a committed line timestamped with the utterance's start time.
4. The next utterance starts where the last one ended. There is no overlap, so there are no duplicates.

**Request parameters**

- `response_format=verbose_json` and `vad=true`.
- `language` = the locked language (§5.4).
- `prompt` = the vocabulary plus the last ~200 characters of committed text, for continuity.
- `audio_ctx` scaled to the clip length, e.g. `min(1500, ceil(sec*50)+64)`.

**Backpressure**

- Only one request is in flight.
- Committed utterances are queued and **never dropped**.
- Partials are skipped first when behind.
- The UI shows the current delay ("delay ~2 s"), defined as the age of the oldest audio not yet in a committed line. It turns amber at > 5 s and red at > 15 s.
- **Backlog longer than the ring** (e.g. after a server restart, on the fallback engine, or with screen recording loading the CPU): the reader keeps its cursor as an absolute sample position. When the audio it needs is no longer in the ring, it reads that range from the master WAV through the same code as `SnapshotRange` (§5.6). The live transcript never gets a gap.

**Stop sequence**

1. Stop capture (as today), so the master WAV is complete.
2. Close the open utterance as a commit.
3. Drain the queue with the still-running server for up to 10 s.
4. Kill the server.
5. If anything is left undrained, `transcript.md` gets a line saying the live transcript ends at `<time>` and that the final transcript covers the rest.
6. Run the final pass as today. It is the complete record regardless.

**Filtering**

- Drop empty results, `[BLANK_AUDIO]`, and a small list of known Whisper hallucinations on near-silent clips (e.g. "Thank you for watching", "Salamat sa panonood"). Drop them only when the clip's energy is low.

**Threading**

- HTTP calls use `HttpWebRequest` multipart from the C# thread.
- Results go into a `ConcurrentQueue`.
- A WinForms timer (~150 ms) drains the queue on the UI thread.
- No PowerShell code runs off the UI thread.

### 5.4 Language

- Language combo options:
  - **Auto (detect then lock)**, the default.
  - **Taglish**: locked to `tl`, with a short Taglish example sentence in the prompt so English stays English.
  - Filipino / Tagalog, English, and the existing others.
- **Auto mode**
  - Requests omit the language until there is ≥ 15 s of speech, or until 3 committed utterances agree on the detected `language`. Then that language is locked.
  - If the detected language is `tl`, lock to Taglish behaviour.
  - The header chip shows "lang: tl (auto)". The owner can change it mid-recording, and the change applies from the next utterance.
- `.en` models stay forced to `en` (existing rule).
- Persist the choice in the existing unused `Settings.Language`.
- The final pass uses the locked language and writes the language Whisper actually used (`result.language`) into the transcript header, instead of "auto".

### 5.5 Live transcript store and live files

- Keep an in-memory, unbounded list of committed lines plus the current partial. This is separate from the TextBox, which may still trim its display.
- Make `$txtLiveFeed` a RichTextBox so the ongoing line can be gray. It keeps the same variable name and role for the tests.
- **Session folder:** `<SaveFolder>\Recording_<stamp>_live\`.
  - `transcript.md`: append-only. A header, then one `[HH:MM:SS] text` line per commit. It is flushed on each commit, so it is crash-safe and can be tailed.
  - `status.json`: rewritten atomically, at most about once per second. Readers may have it open, so retry on sharing violations. It holds:
    - session start and recording state
    - language and whether it is locked
    - model and engine (`server` or `fallback`)
    - current delay
    - current partial text
    - path of the latest snapshot
    - path of the master WAV
    - last update time
  - `snapshots\snap_<HHmmss>.jpg`.
- **Pointer file:** `%LOCALAPPDATA%\AITranscriberStudio\current-session.json`, holding the active (or most recent) session folder. MCP uses it to find the session. On Stop it is updated to say `finished` and to give the final transcript path.

### 5.6 Copy for AI

- Split button next to the Stop button: **Copy for AI ▾** with Buong meeting / Huling 5 min / Huling 15 min.
  - A plain click uses the last-used range (default: last 5 min).
  - A **global hotkey `Ctrl+Alt+C`** does the same while Zoom/Teams has focus. Register it with `RegisterHotKey`. If registration fails, show a notice and keep the in-app button.
- **Clipboard content**
  - Markdown text: header (`# Live meeting transcript (huling 5 min) — <time>`, a `Language · Model · live ASR, maaaring may mali` line), then the lines, then the ongoing line marked `(ongoing — maaaring magbago)`.
  - If a snapshot exists, put it in the same `DataObject` as an image.
  - **The builder must test pasting into claude.ai, ChatGPT (web), and the Claude/Codex desktop apps.** If any of them drops the text when an image is also present, Copy for AI goes text-only, and the separate **📷 Snapshot** button (which also copies the latest image) covers images.
- A small toast confirms it, e.g. "Copied 5 min (43 lines) + snapshot".
- **Copy audio:** writes the chosen range as a WAV into the session folder and puts it on the clipboard as a file (`SetFileDropList`).
  - The range comes from the master WAV through a new C# `SnapshotRange(fromSample, toSample, path)`. It flushes under `_wavLock`, reads the PCM with `FileShare.ReadWrite`, and writes a correct header.
  - This allows ranges longer than the ring buffer, up to the whole meeting.

### 5.7 Snapshots

- In the Audio Sources card, add a **Snapshots** checkbox (**on** by default, as agreed with the owner, then remembered) and a target combo: each monitor, plus the visible top-level windows (title + exe), refreshed on open. The default target is the main monitor until the owner picks a window, and the choice is remembered.
- **Capture method**
  - Window: `PrintWindow` with `PW_RENDERFULLCONTENT`.
  - Monitor: `Graphics.CopyFromScreen`.
  - If a window capture comes back black (some GPU-rendered apps), fall back to FFmpeg `gfxcapture` for that window.
- **Automatic capture:** every 5 s, compare a 64×36 grayscale thumbnail with the last saved one, and save when it changed noticeably (a slide change). Also save once at least every 2 min.
- **Manual:** the 📷 button saves one immediately and copies it to the clipboard.
- Save as JPEG at about 1600 px wide, quality ~80.
- Show a "📷 capturing Zoom" indicator in the header while active, so the owner always knows the screen is being captured.

### 5.8 Optional screen recording (off by default)

- Checkbox "I-record din ang screen (.mp4)". It uses the same target as Snapshots, or a monitor.
- FFmpeg runs through `ProcRunner`: `ddagrab` for a monitor, `gfxcapture` for a window. It records at 5 fps into `Recording_<stamp>_screen.mkv` (mkv survives a crash).
- **Encoder:** probe once per app start (cached), in this order:
  1. `h264_qsv`
  2. `h264_nvenc`
  3. `h264_amf`
  4. `h264_mf`
  5. `libx264 -preset ultrafast`
- **On Stop**
  - Stop gracefully: send `q` on stdin. This needs a small additive `WriteInput` method on ProcRunner.
  - Then mux with the master WAV into `Recording_<stamp>.mp4` (`-c:v copy -c:a aac`), aligned using the recorded start-time offset between audio and video.
  - Keep the mkv only if the mux fails.
- The FFmpeg call must keep the local-only `-protocol_whitelist` policy where it applies.
- If the live delay goes over 15 s while recording the screen, show a hint that screen recording may be slowing transcription.

### 5.9 MCP server: `AITranscriber.exe --mcp`

- New mode in `src/Program.cs`: an MCP stdio server (newline-delimited JSON-RPC).
  - It must skip WinForms setup and must **never** show a MessageBox. Errors go to stderr or JSON-RPC errors.
  - It must not take the install or session leases (it must not block setup or uninstall).
  - `AITranscriber.exe` is a GUI-subsystem exe. The builder must confirm that redirected stdio works when Claude Code or Codex launch it. If it doesn't, ship a tiny console-subsystem companion exe and add it to the allow-lists.
- It reads `current-session.json` and that session's folder; the only files it writes are the WAV clips `get_audio_clip` saves in that folder. No network.
- **Tools**
  - `get_live_transcript(last_minutes?)`: same markdown as Copy for AI, including the ongoing line. With no argument it returns the whole session. When nothing is recording, it returns the most recent session (final transcript if available) and says so.
  - `get_session_info()`: the status.json content.
  - `get_latest_snapshot()`: MCP image content of the latest snapshot.
  - `get_audio_clip(last_minutes)`: writes a WAV in the session folder via the same range logic (reading the master WAV with ReadWrite sharing) and returns its path. Most agents can't consume audio directly.
- **Install-folder lock.** Claude Code and Codex keep MCP servers running for their whole session, which locks `AITranscriber.exe`. Setup (repair or upgrade) and uninstall therefore:
  - find processes whose image is this install's `AITranscriber.exe` with `--mcp` on the command line;
  - end them before publishing or removing files. They are stateless and only read the session, except `get_audio_clip`, which saves the requested clip as a new WAV in the session folder; the agent restarts them on its next call.
  Add installer tests for this.
- In the app, a **"Connect AI agent"** help dialog shows and copies:
  - `claude mcp add --scope user ai-transcriber "--" "<install dir>\AITranscriber.exe" --mcp`
  - the equivalent Codex `config.toml` snippet.

### 5.10 Fallback

- If `whisper-server.exe` is missing, fails to start, or dies twice, live mode uses the existing per-chunk `whisper-cli` path. Show "Live engine: basic (mas mabagal)".
- The existing path is kept with two cheap fixes:
  - use the locked language instead of per-chunk `auto`;
  - feed the store and the live files, so Copy for AI and MCP still work.
- Its existing variables (`$script:chunkWav`, `chunkBusy`, `chunkRunner`) stay, so the smoke tests keep working.

### 5.11 Final pass

- Unchanged, except:
  - it uses the locked language;
  - the header gets the real detected language;
  - `transcript.md` gets a closing line pointing at the final `_Transcript.txt`;
  - `current-session.json` is marked finished.

## 6. Testing and acceptance

**Existing tests**

- All existing tests stay green: `InstallerTests.exe all`, `Test-*.ps1`, and both smoke harnesses.
- New C# goes **inside** the first Add-Type block only if it compiles with that block's references. Code that needs System.Drawing (snapshots) goes in a **second** Add-Type block placed after it.

**New automated tests**

- Segmenter: synthetic audio (tones and silence of known lengths). Checks commit points, forced cuts at 15 s, no lost samples, and no overlap.
- Backpressure: with a slow fake server, committed utterances are never dropped and partials are skipped.
- A fake whisper-server (a small HTTP stub) for lifecycle tests: ready, crash, restart, then fallback.
- Live files: append-only transcript, atomic status.json, and the pointer file.
- Copy-for-AI formatting for each range, including the ongoing line.
- `SnapshotRange` WAV correctness while recording.
- MCP: `initialize`, `tools/list`, and `tools/call` for each tool against a fixture session folder.
- Installer: the new files are published, verified, and removed on uninstall; RuntimeVersion bump; catalog validation with the `Vad` artifact.

**Manual acceptance on the owner's PC** (small model, a real Taglish meeting or recording)

- Delay definitions:
  - **Commit delay**: from the end of an utterance (the start of the pause) to its committed line on screen. Target: median ≤ 2 s, 95th percentile ≤ 4 s.
  - **First-text delay**: from the start of speech to the first gray partial. Target: median ≤ 2.5 s.
  - Both are measured with screen recording off. The app logs both per utterance into a debug log so they can be measured.
- No missing speech in the live transcript compared with the final pass.
- No language flipping.
- Copy for AI pastes correctly into claude.ai, ChatGPT, and Claude Code.
- MCP tools work from Claude Code mid-meeting.
- With screen recording on, the delay is reported honestly.

## 7. Decided by the owner

- Option A, a resident whisper-server.
- All three handoff paths: Copy for AI, live files, and MCP.
- Snapshots by default, screen recording optional and off by default, no in-app video preview.
- Ranges: whole meeting, last 5 min, last 15 min. Copies include the latest realtime text up to the moment of the click, with the ongoing line marked.

## 8. Builder's calls made in this document (the owner can override)

- Commit thresholds: 600 ms pause, 15 s maximum utterance, ~1 s partial cadence.
- Language lock rule: ≥ 15 s of speech or 3 agreeing utterances.
- Hotkey `Ctrl+Alt+C`.
- Folder layout and file names under `<SaveFolder>\Recording_<stamp>_live\`.
- MCP as a mode of `AITranscriber.exe` rather than a new program.
- Snapshot cadence (5 s check, 2 min minimum), format, and size.
- The snapshot target defaults to the main monitor until a window is picked.
- MCP processes are ended by setup and uninstall (instead of asking the owner to close their AI agents first).
- When the backlog is longer than the ring buffer, the reader falls back to the master WAV. At Stop, the queue is drained for up to 10 s before the server is killed.
- The whisper.cpp pin may move to v1.9.6 only if b5454's server lacks the per-request options, and only with the final-pass comparison as proof.
- The definitions of the commit delay and the first-text delay, and their targets.
- The Copy for AI split button sits next to `$btnRecord`, which narrows to make room (the File tab does the same with Start and Cancel).
- Server thread count `min(6, cores-1)`. This hybrid CPU saturates around 6–8 threads.

## 9. Left to the builder

- Exact energy-detector parameters, the hallucination list, and the audio_ctx formula (tune against real recordings).
- How the RichTextBox renders the gray partial line, and the toast style.
- The VAD artifact's exact revision, hash, and size.
- The window-enumeration details.
- Whether partial requests use slightly smaller `audio_ctx` than commits.
