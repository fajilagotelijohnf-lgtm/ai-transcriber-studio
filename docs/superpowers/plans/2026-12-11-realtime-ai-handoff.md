# Realtime Transcript and AI Handoff Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make live transcription in AI Transcriber Studio genuinely realtime (about 1–3 s). Let the owner hand the live transcript, screen snapshots and audio to any AI agent while a meeting is still running, through Copy for AI, live files and MCP.

**Architecture:**
- A resident `whisper-server.exe` (bound to 127.0.0.1) replaces the per-chunk `whisper-cli` respawn.
- A new C# `LiveTranscriber` thread in the existing AudioEngine `Add-Type` block reads the recorder's ring buffer without consuming it. It cuts utterances on pauses, posts partial and final decodes over HTTP, and feeds a thread-safe `LiveStore`. That store writes the session's live files.
- The PowerShell UI only polls (the existing pattern).
- MCP is a new `--mcp` mode of `AITranscriber.exe` that reads the session files.

**Tech Stack:** PowerShell 5.1, WinForms (STA), C# 5 compiled by `Add-Type` and by .NET Framework 4 `csc.exe`, whisper.cpp b5454 (`whisper-server`, Silero VAD), FFmpeg 9.0.2.

**Spec:** `docs/superpowers/specs/2026-12-11-realtime-ai-handoff-design.md`. Read it before any task. Section numbers below (§) refer to it.

## Global Constraints

**Build and integrity**

- Work from a short checkout path such as `C:\src\ats`. Installer tests fail when long temp paths go past the 160-character install-path cap.
  - Before Task 1: `git worktree add C:\src\ats feature/realtime-ai-handoff`, then work there.
- Never attach a PowerShell scriptblock to a `Process` event or to any event raised off the UI thread. Background work stays in C#. The UI polls it with `System.Windows.Forms.Timer`.
- After every change to `resources/Transcriber-UI.ps1`, run `Build.ps1`. It rewrites `ScriptSha256`.
  - Commit the regenerated `resources/dependencies.json` together with the script.
  - Never change `OriginalScriptSha256`.
  - Keep the script's bytes UTF-8 with BOM and its line endings as they are (`.gitattributes -text`).
- Version **1.3.0**: `dependencies.json` `"Version"` and `src/Program.cs` `AssemblyVersion`/`AssemblyFileVersion` `1.3.0.0`, changed together (Task 2).

**C# blocks inside the UI script**

- The first `Add-Type -TypeDefinition @'…'@` block in the UI script must still be the AudioEngine block.
  - New C# in it may use only mscorlib and System.dll types (`System.Net`, `System.Net.Sockets`, `System.Collections.Concurrent`, `System.Threading`). Tests compile it standalone with no extra references.
- Code needing System.Drawing or System.Windows.Forms goes in a **second** `Add-Type` block, placed after the first, with `-ReferencedAssemblies System.Drawing, System.Windows.Forms`.

**Names the smoke tests rely on (keep them)**

`$btnRecord` (texts `Start Recording` / `Stop and Build Transcript`), `$txtLiveFeed`, `$txtLiveDest`, `$pillLive`, `$cmbLang`, `$cmbFileLang`, `$btnManageModels`, `$script:chunkWav`, `$script:chunkBusy`, `$script:chunkRunner`, `$script:masterWav`, `$script:tempDir`, `$script:liveStart`, `$script:recordingSessionActive`, `$script:finalizing`, `$script:childProcs`, `$script:uiBusy`. Also the markers `function C (`, `#  TOOL / MODEL DISCOVERY`, `$M      = 24` and `#  STATE`, and the literal `'-protocol_whitelist', 'file,pipe'`.

**Network and file locations**

- Only 127.0.0.1. No new download at app runtime. Every new download goes through the pinned catalog: https, SHA256, exact byte size.
- The app never writes into the install folder.
  - Session output goes to `<SaveFolder>\Recording_<stamp>_live\`.
  - The pointer file is `%LOCALAPPDATA%\AITranscriberStudio\current-session.json`.

**Fixed values from the spec**

| Setting | Value |
|---|---|
| Sample rate | 16 kHz mono |
| Pause to commit | 600 ms |
| Maximum utterance | 15 s; a forced cut goes at the lowest-energy 30 ms frame in the last 2 s |
| Partial cadence | ~1 s |
| Ring buffer | ≥ 120 s |
| Drain at Stop | ≤ 10 s |
| Delay colours | amber > 5 s, red > 15 s |
| Server threads | `min(6, cores-1)` |
| `audio_ctx` | `min(1500, ceil(sec*50)+64)` |
| Language lock | after ≥ 15 s of committed speech, or 3 consecutive agreeing commits |
| Hotkey | `Ctrl+Alt+C` |
| Snapshot check | every 5 s; save on change, and at least every 2 min |
| Snapshot image | JPEG, 1600 px wide, quality 80 |
| Screen recording | 5 fps; encoder order `h264_qsv`, `h264_nvenc`, `h264_amf`, `h264_mf`, `libx264 -preset ultrafast` |

**Clipboard and MCP text (exact copy)**

- Ongoing marker: `(ongoing — maaaring magbago)`.
- Header line 1: `# Live meeting transcript (<range>) — <h:mm tt>`. `<range>` is one of `buong meeting`, `huling 5 min`, `huling 15 min`, `huling N min`.
- Header line 2: `Language: <label> · Model: <model> · live ASR, maaaring may mali`.

## Review Focus

The failure cases most likely to bite the owner. Each one has a test in the task named.

1. **Capture stops mid-meeting** (headset unplugged, so `CheckResult` throws and recording stops). Expected: the live engine stops cleanly, everything already heard is committed or marked, the WAV is final, and the app is usable. Test: Task 7 `live transcriber stops cleanly when audio source ends early`.
2. **Long meeting** (3 h, ~25,000 lines). Expected: whole-meeting Copy for AI and MCP still return every line quickly. The on-screen feed may trim, but the store never does. Test: Task 6 `store keeps 25000 lines and formats whole meeting under 500 ms`.
3. **Clipboard held by another app** (the clipboard is busy). Expected: a toast like "Clipboard busy, subukan ulit"; no crash, no hang. Test: Task 10 `Copy for AI reports busy clipboard instead of throwing`.
4. **Port taken between picking it and the server starting**, or a server that never becomes ready. Expected: one retry on a fresh port, then the fallback engine, with a visible "Live engine: basic (mas mabagal)". Test: Task 8 `server start retries once then falls back`.
5. **Silence or music for minutes** (Whisper hallucinates "Thank you for watching", or loops "ang ang ang …"). Expected: nothing like that is committed. Test: Task 7 `hallucinations and repetition loops are not committed`.

---

### Task 1: Verify the pinned runtime and record artifact pins

This task changes no product code. It proves the spec's assumptions about b5454 and records values that later tasks need.

> **Ask the owner before the downloads in this task.** Two files: the pinned whisper.cpp zip from github.com, about 9 MB, and `ggml-silero-v6.2.0.bin` from huggingface.co, about 0.9 MB.

**Files:**
- Create: `tests/fixtures/whisper-server/verbose-tl.json` (a real server response)
- Create: `docs/superpowers/plans/2026-12-11-runtime-notes.md` (the recorded facts)

**Interfaces:**
- Produces: the facts later tasks rely on, all in `runtime-notes.md`:
  - the VAD pin: revision URL, SHA256, exact byte size;
  - the list of entries in the b5454 zip;
  - the DLLs `whisper-server.exe` imports;
  - the confirmed request fields;
  - the response shape;
  - the decision on the whisper.cpp version (keep b5454 or bump).

- [ ] **Step 1: Download and hash-check the pinned zip.** URL and hash are in `resources/dependencies.json` (`Whisper`). Expected: the SHA256 equals `6ba69e3482d7826214f90a6a9c84ca07782aec1e1d0c6a7c30c994fd5d816ccb`.
- [ ] **Step 2: List the zip entries and record them.** Expected: `whisper-server.exe` is present. If it is missing, stop and report to the owner, because the spec's approach fails.
- [ ] **Step 3: Record the DLL imports of `whisper-server.exe`** (`dumpbin /dependents`, or a PE-import reader in PowerShell). Expected: the imports are only `whisper.dll`, `ggml*.dll`, system DLLs and the VC runtime. No `SDL2.dll`.
- [ ] **Step 4: Pin the VAD model.**
  - Resolve the current commit of `huggingface.co/ggml-org/whisper-vad`.
  - Download `ggml-silero-v6.2.0.bin` through `/resolve/<commit>/`.
  - Record the URL, SHA256 and exact byte count.
- [ ] **Step 5: Exercise the server.**
  - Command: `whisper-server.exe -m <installed ggml-small.bin> --host 127.0.0.1 --port 18080 -t 6 -bs 1 -bo 1 -vm <vad> -nlp`.
  - `GET /health` must return 200 once the server is ready.
  - Then POST `/inference` with a 16 kHz mono WAV of Tagalog speech, and the fields `response_format=verbose_json`, `language=tl`, `audio_ctx=564`, `vad=true`, `prompt=test`.
  - Save the response to `tests/fixtures/whisper-server/verbose-tl.json`.
  - Expected: HTTP 200 and JSON with top-level `"text"` and `"language"`. Record whether `language` is the full name (e.g. `"tagalog"`) or a code.
- [ ] **Step 6: POST the same WAV with `language=auto`.** Expected: `"language"` holds the detected language. Record the value.
- [ ] **Step 7: Decide the whisper.cpp version.** If Steps 5–6 succeeded, keep b5454 and record "no bump". Otherwise follow spec §5.2 *Whisper version* (bump to v1.9.6, with the final-pass comparison as proof) before Task 2, and record the new pins.
- [ ] **Step 8: Commit.** `git add tests/fixtures/whisper-server docs/superpowers/plans/2026-12-11-runtime-notes.md` then `git commit -m "Record whisper-server and VAD runtime facts"`.

### Task 2: Installer ships `whisper-server.exe` and the Silero VAD model

**Files:**
- Modify:
  - `src/Catalog.cs` (`Artifact Vad` data member and validation)
  - `src/InstallEngine.cs:119,125,128,164-170,203` and the space estimate near line 87
  - `src/PublicationTransaction.cs:31-36`
  - `src/WindowsIntegration.cs:93-98`
  - `src/NativeRuntime.cs:27-32`
  - `src/Program.cs:9-10`
  - `resources/dependencies.json`
  - `resources/THIRD-PARTY-NOTICES.md`
  - `tests/Test-Catalog.ps1`
- Test: `tests/InstallationTests.cs`, `tests/TransactionTests.cs`, `tests/WindowsTests.cs`, `tests/Tests.cs`

**Interfaces:**
- Consumes: the Task 1 pins.
- Produces:
  - the installed files `whisper-server.exe` (UTF-8 manifest patched) and `ggml-silero-v6.2.0.bin`, both in the install folder;
  - `const string RuntimeTag = "utf8-manifest-v2"` in `InstallEngine`. It replaces every literal `"utf8-manifest-v1"` (four sites) with `c.Whisper.Id+"/"+c.Ffmpeg.Id+"/"+RuntimeTag`;
  - `Catalog.Vad` (type `Artifact`, required, and validated like `Whisper`).

- [ ] **Step 1: Write the failing tests.**
  - In `Tests.cs`:
    - `Check(c.Vad!=null && c.Vad.Url.Contains("ggml-org/whisper-vad") && c.Vad.Url.EndsWith("ggml-silero-v6.2.0.bin"),"VAD model pinned")`
    - `Check(c.Version=="1.3.0","catalog version 1.3.0")`
  - In `InstallationTests.cs`, add `whisper-server.exe` to the fake whisper zip (`Release/` folder, as the other fixture entries are). Add a fake VAD artifact served by the existing fake transfers.
  - Then assert after install:
    - `File.Exists(dir\whisper-server.exe)` and `File.Exists(dir\ggml-silero-v6.2.0.bin)`;
    - both are in `record.OwnedFiles` with hashes;
    - `record.RuntimeVersion.EndsWith("/utf8-manifest-v2")`.
  - In `WindowsTests.cs`: uninstall removes both files and does not refuse them as unknown.
  - Regression for the `KnownOwned` regex: `ggml-cpu-x64-v2.dll` is known-owned.
  - In `TransactionTests.cs`: publishing `whisper-server.exe` and `ggml-silero-v6.2.0.bin` is allowed, and `whisper-stream.exe` is still rejected ("Unrecognized publication path").
  - In `Test-Catalog.ps1`: the `Vad` artifact is https, uses SHA256, has 64 hex characters and DownloadBytes > 0. The model count is still 9.
- [ ] **Step 2: Build and run the tests to see them fail.** Run `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Build.ps1; .\build\InstallerTests.exe all`. Expected: FAIL `VAD model pinned`.
- [ ] **Step 3: Implement.**
  - Add `[DataMember] public Artifact Vad` and include `Vad` in the `Validate` artifact loop.
  - In `ExtractRuntime`, keep `whisper-server.exe`.
  - Let the runtime exe filter at line 128 also pass `whisper-server.exe`.
  - Add `whisper-server.exe` to `RuntimeName` and to the `RuntimeVerified` hash set.
  - Call `RuntimeManifest.EnsureUtf8` on `whisper-server.exe` as well as `whisper-cli.exe`.
  - Download the VAD model with `transfers.FetchAsync(c.Vad, …)`, during setup, whenever it is not verified on disk. Publish it as `ggml-silero-v6.2.0.bin`.
  - Add the VAD's `DownloadBytes` to the space estimate.
  - Add both file names to `PublicationTransaction.Allowed` and `WindowsIntegration.KnownOwned`. Fix the `KnownOwned` regex to `^ggml-cpu-[a-z0-9-]+\.dll$`.
  - `NativeRuntime.Check` also runs `whisper-server.exe --help`. Require exit code 0 and that the output contains `--vad-model`.
  - `dependencies.json`: add the `Vad` object from Task 1 and set `"Version": "1.3.0"`. `Program.cs`: `1.3.0.0`.
  - `THIRD-PARTY-NOTICES.md`: add Silero VAD (MIT, snakers4/silero-vad, via ggml-org/whisper-vad).
- [ ] **Step 4: Run all installer tests.** Run `.\Build.ps1 -Test; .\build\InstallerTests.exe all; powershell -NoProfile -File .\tests\Test-Catalog.ps1`. Expected: `RESULT … passed` with exit code 0, and all catalog checks PASS.
- [ ] **Step 5: Check the real package.** Run `.\build\InstallerTests.exe --smoke-small` (real downloads; allow more than 2 GB of disk). Expected: PASS. `whisper-server.exe --help` runs from the smoke install folder, and its embedded manifest contains `activeCodePage` `UTF-8`.
- [ ] **Step 6: Commit.** Commit message: "Ship whisper-server and Silero VAD with the runtime".

### Task 3: Audio core: longer ring, non-destructive reads, WAV ranges

**Files:**
- Modify: `resources/Transcriber-UI.ps1`, the AudioEngine block (`CoreAudio`, lines ~815–1131)
- Create test: `tests/Test-LiveEngine.ps1`
  - It compiles the first Add-Type block, as `Test-AudioCore.ps1` lines 1-5 do.
  - It drives `CoreAudio` through reflection: set `_wav`, `_recRunning`, and so on, and call the private `WriteSamples`.

**Interfaces:**
- Produces, on `AudioEngine.CoreAudio`:
  - `public static int ReadSamples(long fromSample, short[] dst, int count)`
    - Copies up to `count` samples starting at absolute position `fromSample`, without moving any cursor.
    - Serves from the ring when the range is still there. Otherwise it reads from the master WAV: flush under `_wavLock`, then open with `FileAccess.Read, FileShare.ReadWrite` at byte `44 + 2*fromSample`.
    - Returns the number of samples copied: 0 when `fromSample >= RecordedSamples`, and -1 when there is no recording or WAV.
  - `public static bool SnapshotRange(long fromSample, long toSample, string wavPath)`
    - Writes a valid 16 kHz mono 16-bit WAV of that range, clamped to `[0, RecordedSamples]`.
    - Uses `ReadSamples` and `SaveWavFile`.
  - `public static DateTime RecordingStartUtc { get; }`
    - Set in `StartRecording` immediately before the worker starts.
  - `TailSeconds` becomes `120`.
  - `ExportRecentChunk` stays unchanged (fallback path).

- [ ] **Step 1: Write the failing tests in `Test-LiveEngine.ps1`.**
  - `ring read returns exact samples without consuming`:
    - Write 3 s of ramp samples (value = index % 30000) through `WriteSamples`.
    - `ReadSamples(16000, buf, 8000)` returns 8000 with `buf[0]==16000`.
    - Calling it again returns the same data.
    - `ExportRecentChunk` still returns a chunk afterwards.
  - `read beyond ring falls back to master WAV`:
    - Write 130 s of ramp samples into a fixture `_wav` FileStream opened exactly as `StartRecording` opens it.
    - `ReadSamples(0, buf, 100)` returns 100 with `buf[5]==5`.
  - `read at end returns zero`: `ReadSamples(RecordedSamples, buf, 10) == 0`.
  - `snapshot range is a valid WAV while recording`:
    - `SnapshotRange(16000, 48000, p)` gives a file of length `44 + 64000`.
    - It starts with `RIFF`; the data chunk size is 64000; the first sample is 16000.
    - The `_wav` stream is still open and writable afterwards.
- [ ] **Step 2: Run the tests and check they fail.** Run `powershell -NoProfile -File .\tests\Test-LiveEngine.ps1`. Expected: FAIL, `ReadSamples` not found.
- [ ] **Step 3: Implement** `ReadSamples`, `SnapshotRange`, `RecordingStartUtc` and `TailSeconds = 120`.
- [ ] **Step 4: Run the new tests and the old audio tests.** Run `Test-LiveEngine.ps1`, `Test-AudioCore.ps1` and `Test-CaptureFailure.ps1`. Expected: all PASS.
- [ ] **Step 5: Rebuild and commit.** Run `.\Build.ps1 -Test`, then commit the script and `dependencies.json` with the message "Add non-destructive audio reads and WAV range snapshots".

### Task 4: Utterance segmenter

**Files:**
- Modify: `resources/Transcriber-UI.ps1` (new class in the AudioEngine block)
- Test: `tests/Test-LiveEngine.ps1`

**Interfaces:**
- Produces:

```csharp
public enum SegmentKind { Start, Commit }
public sealed class SegmentEvent { public SegmentKind Kind; public long FromSample; public long ToSample; public bool Forced; }
public sealed class UtteranceSegmenter {
    public UtteranceSegmenter(int pauseMs, int maxUtteranceMs);   // production: 600, 15000
    public long Position { get; }            // absolute samples consumed so far
    public long OpenFrom { get; }            // -1 when no utterance is open
    public List<SegmentEvent> Feed(short[] buf, int count);
    public SegmentEvent Flush();             // commits the open utterance (Stop); null if none
}
```

- Frames are 30 ms (480 samples).
- A frame counts as speech when its RMS (normalised to −1..1) is at least `max(0.006, 3.0 × noiseFloor)`.
  - `noiseFloor` starts at 0.002.
  - It follows non-speech frames through an exponential moving average with α = 0.05, clamped to 0.0005..0.05.
- `Start`:
  - Fires after 3 consecutive speech frames.
  - `FromSample` = the first speech frame minus a 200 ms pre-roll, clamped to at least the previous commit's `ToSample`.
- `Commit` (pause):
  - Fires after `pauseMs` of non-speech.
  - `ToSample` = the end of the last speech frame plus 200 ms, but never past `Position`.
- Forced `Commit`:
  - Fires when the open length reaches `maxUtteranceMs`.
  - `ToSample` = the start of the lowest-RMS frame within the last 2 s.
  - The next utterance opens at that same sample (`Start` is emitted at once if speech continues).

- [ ] **Step 1: Write the failing tests.** Synthesise test audio in PowerShell: a sine at 440 Hz for "speech", zeros for silence, and seeded pseudo-random noise for "noise".
  - `tone then pause commits once`: 2 s tone (amplitude 0.3) + 1 s silence.
    - Events: `Start` then `Commit`.
    - `Commit.FromSample == 0`.
    - `Commit.ToSample` is between 32000 and 36800.
    - `Forced == $false`.
  - `silence only yields nothing`: 10 s of zeros gives no events.
  - `speech over steady noise is detected`: noise at RMS 0.003 for 3 s, then tone 0.3 for 2 s, then noise for 1 s. There is exactly one `Commit`, and its `FromSample` lies within 2.7–3.0 s × 16000.
  - `long speech is force-cut at the quietest frame`:
    - 20 s tone at 0.3, with amplitude 0.02 during 13.97–14.03 s.
    - The first `Commit` has `Forced == $true`, and its `ToSample` is within ±480 samples of 14.0 s × 16000.
    - The next `Start.FromSample` equals that `ToSample`.
  - `commits never overlap and cover all speech`:
    - Alternate 1.5 s tone and 0.8 s silence 10 times, fed in random chunk sizes from 1 to 2000 samples (fixed seed).
    - Commits are ordered and non-overlapping.
    - Every tone interval lies inside one commit.
  - `flush commits open utterance`: 3 s tone with no pause, then `Flush()`. The result's `ToSample` equals `Position`.
- [ ] **Step 2: Run the tests and check they fail.** Expected: FAIL, type `AudioEngine.UtteranceSegmenter` not found.
- [ ] **Step 3: Implement `UtteranceSegmenter`.**
- [ ] **Step 4: Run the tests.** Expected: all PASS.
- [ ] **Step 5: Rebuild and commit.** Message: "Add pause-based utterance segmenter".

### Task 5: whisper-server client and response parsing

**Files:**
- Modify: `resources/Transcriber-UI.ps1` (AudioEngine block)
- Test: `tests/Test-LiveEngine.ps1` (plus a `FakeWhisperServer` C# helper compiled inside the test from a `TcpListener`)

**Interfaces:**
- Produces:

```csharp
public sealed class InferenceOptions { public string Language; /* "auto" or a code */ public string Prompt; public int AudioCtx; public bool Vad = true; }
public sealed class InferenceResult { public bool Ok; public string Text; public string LanguageCode; public string Error; public int ElapsedMs; }
public interface IWhisperBackend { InferenceResult Transcribe(short[] pcm, int count, InferenceOptions o); }
public sealed class WhisperServerClient : IWhisperBackend {
    public WhisperServerClient(string baseUrl, int timeoutMs);    // e.g. "http://127.0.0.1:18080", 30000
    public bool IsHealthy(int timeoutMs);                          // GET /health → 200
    public InferenceResult Transcribe(short[] pcm, int count, InferenceOptions o);
}
public static class MiniJson { public static string ReadTopLevelString(string json, string key); }   // null when absent
public static class LangCodes { public static string FromWhisperName(string nameOrCode); }         // "tagalog"→"tl", "english"→"en", code→code
```

- `Transcribe` builds a multipart/form-data POST to `/inference` with these fields:
  - `file` (an in-memory WAV)
  - `response_format=verbose_json`
  - `language`
  - `audio_ctx`
  - `vad=true|false`
  - `prompt`, only when not empty
  - `suppress_nst=true`
- It uses `HttpWebRequest`, and sets `Proxy = null` so a system proxy can never route loopback traffic.
- `LangCodes` must cover every language the UI offers: English, Tagalog, Spanish, Japanese, Chinese, Korean.

- [ ] **Step 1: Write the failing tests.**
  - `parses real server response`: `MiniJson.ReadTopLevelString` on `tests/fixtures/whisper-server/verbose-tl.json` returns non-empty `text`, and `LangCodes.FromWhisperName(language)` returns `tl`.
  - `json unicode escapes`: parsing `{"segments":[{"text":"x"}],"text":"ma\u00f1ana \"q\"","language":"spanish"}` gives text `mañana "q"`, and `LangCodes` gives `es`.
  - `client posts expected fields`: against `FakeWhisperServer`, the recorded request contains the form fields `language=tl`, `audio_ctx=564`, `vad=true`, and a `file` part whose bytes start with `RIFF`.
  - `client reports timeout`: with the fake delaying 3 s and the client timeout at 1000, `Ok == $false` and `Error` is not empty.
  - `health check`: the fake answers 200 on `/health`, so `IsHealthy(500)` is true. When it answers 503, it is false.
- [ ] **Step 2: Run the tests and check they fail.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests.** Expected: all PASS.
- [ ] **Step 5: Rebuild and commit.** Message: "Add whisper-server HTTP client".

### Task 6: LiveStore, session files and AI formatting

**Files:**
- Modify: `resources/Transcriber-UI.ps1` (AudioEngine block)
- Create: `tests/fixtures/live-session/`
  - `transcript.md`
  - `status.json`
  - `expected-last5.md`
  - `expected-all.md`
  - These are golden files, shared with Task 13.
- Test: `tests/Test-LiveEngine.ps1`

**Interfaces:**
- Produces:

```csharp
public sealed class LiveLine { public long StartSample; public DateTime WallClock; public string Text; public string Lang; }
public sealed class LiveSessionInfo { public DateTime StartLocal; public string Model; public string LanguageLabel; public string Engine; public string MasterWav; public string FinalTranscript; public bool Finished; }
public sealed class LiveStore {
    public LiveStore(string sessionDir, LiveSessionInfo info, string pointerPath);   // creates dir, writes header + pointer
    public void Commit(LiveLine line);            // appends "[HH:mm:ss] text" to transcript.md and flushes
    public void SetPartial(string text);          // "" clears
    public void UpdateStatus(double delaySec, string latestSnapshot, bool recording);  // atomic status.json, ≤ 1/s
    public void SetLanguageLabel(string label);
    public void Finish(string finalTranscriptPath, string note);  // closing line(s) in transcript.md, pointer → finished
    public LiveLine[] Lines();                    // copy, never trimmed
    public string Partial { get; }
    public int Version { get; }                   // increments on every change (UI polls this)
    public LiveSessionInfo Info { get; }
}
public static class LiveFormat {
    public static string ForAi(LiveSessionInfo info, LiveLine[] lines, string partial, int lastMinutes /*0 = all*/, DateTime nowLocal);
    public static string Json(string s);          // JSON string escaping helper
}
```

- The `transcript.md` header is `# Live transcript — <yyyy-MM-dd HH:mm>`, then `Model: … · Engine: …`, then a blank line.
- `status.json` keys, in this order:
  - `sessionStart` (ISO 8601 local)
  - `recording`, `finished`
  - `language`, `languageLocked`
  - `model`, `engine`
  - `delaySeconds`
  - `partial`
  - `latestSnapshot`
  - `masterWav`, `finalTranscript`
  - `transcriptPath`
  - `updated`
- The pointer file holds `{"sessionDir":"…","status":"recording|finished","updated":"…"}`.
- All writes are atomic: write a temp file, then `File.Replace` (or `Move` when the target is missing). Retry 5× at 50 ms on sharing violations.
- `ForAi` output follows the exact copy in Global Constraints. Line rules:
  - Each line is `[HH:mm:ss] text`.
  - A non-empty partial becomes `[<now HH:mm:ss>] (ongoing — maaaring magbago) <partial>`.
  - With no lines and no partial, the body is `(wala pang nasasabi)`.
  - When `info.Finished`, the output ends with `Status: tapos na ang recording — final transcript: <path>`.
  - The time uses `CultureInfo("en-US")` for `h:mm tt`.

- [ ] **Step 1: Write the golden fixtures and the failing tests.**
  - `format last 5 minutes matches golden`: build lines from `transcript.md`, with `now` 14:41:05 and partial `so ang tanong ko lang is kung`. `ForAi(…,5,…)` equals `expected-last5.md` byte for byte.
  - `format whole meeting matches golden`.
  - `empty session says wala pang nasasabi`.
  - `commit appends and survives reopen`: after 3 commits, `transcript.md` holds the header plus 3 lines. Reading it with `FileShare.ReadWrite` while the store is live works.
  - `status json is atomic and parseable`: 200 rapid `UpdateStatus` calls while another thread repeatedly reads and `ConvertFrom-Json`s the file. Zero parse failures. `partial` round-trips a string containing quotes, a backslash, a newline and `ñ`.
  - `pointer file tracks session`: after construction, the pointer's `status` is `recording`. After `Finish`, it is `finished`.
  - `store keeps 25000 lines and formats whole meeting under 500 ms` (Review Focus 2).
- [ ] **Step 2: Run the tests and check they fail.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests.** Expected: all PASS.
- [ ] **Step 5: Rebuild and commit.** Message: "Add live transcript store, session files and AI format".

### Task 7: LiveTranscriber orchestrator

**Files:**
- Modify: `resources/Transcriber-UI.ps1` (AudioEngine block)
- Test: `tests/Test-LiveEngine.ps1` (fake audio source and fake backend; no HTTP)

**Interfaces:**
- Consumes:
  - `UtteranceSegmenter` (Task 4)
  - `IWhisperBackend`, `InferenceOptions` and `LangCodes` (Task 5)
  - `LiveStore` (Task 6)
  - `CoreAudio.ReadSamples` and `RecordedSamples` (Task 3)
- Produces:

```csharp
public interface ILiveAudio { long Available { get; } int Read(long from, short[] dst, int count); bool Ended { get; } }
public sealed class CoreAudioLiveAudio : ILiveAudio { }   // wraps CoreAudio; Ended = !CoreAudio.IsRecording
public sealed class LiveOptions { public string LanguageMode; /* "auto","taglish", or a code */ public string Vocabulary; public int PartialIntervalMs = 1000; public string MetricsCsvPath; }
public sealed class LiveTranscriber : IDisposable {
    public LiveTranscriber(ILiveAudio audio, IWhisperBackend backend, LiveStore store, LiveOptions o);
    public void Start();                          // background thread "LiveTranscriber"
    public bool Stop(int drainMs);                // flush open utterance, drain queue ≤ drainMs; true if everything committed
    public void SetLanguageMode(string mode);     // applies from the next request
    public string LockedLanguage { get; }         // null until locked
    public string LanguageLabel { get; }          // e.g. "Taglish (tl)", "English (en) · auto", "auto-detecting"
    public double DelaySeconds { get; }
    public int ConsecutiveFailures { get; }       // backend failures in a row
    public string LastError { get; }
}
```

**Behaviour**
- **Request priority.** One request at a time. Pending commits always go before partials.
  - A partial is sent only when no commit is queued, an utterance has been open at least 1.0 s, and at least `PartialIntervalMs` has passed since the last partial.
  - A partial covers `[OpenFrom, Available)`, at most 15 s.
- **Language.**
  - `taglish` sends `tl`, and appends this to the prompt: `Okay, so yung meeting natin today is about the budget, tapos i-review natin yung timeline.`
  - `auto` sends `auto` until the language is locked, using the lock rule from Global Constraints. A detected `tl` locks as `taglish`.
- **Prompt.** The vocabulary, plus the last 200 characters of committed text.
- **Delay.** `DelaySeconds` is the age of the oldest audio that is neither committed nor covered by the latest partial: `(Available − oldestUncovered) / 16000`. It is 0 when nothing is pending. This refines spec §5.3, so a fresh gray line counts as on time.
- **Commit filter.** Drop a commit result when any of these holds:
  - the trimmed text is empty, or is `[BLANK_AUDIO]`;
  - the text matches (case-insensitive) one of `thank you for watching`, `thanks for watching`, `salamat sa panonood`, `subscribe`, `[music]`, `(music)`, and the clip's RMS is < 0.01;
  - one word repeated more than 6 times in a row is collapsed to 3 occurrences before the line is stored.
- **Backend failure.** Retry a failed commit request once. If it fails again, store the line as `[HH:mm:ss] [hindi ma-transcribe ang bahaging ito]` so the gap stays visible.
- **Metrics.** Per commit, append `utteranceEndSample,commitDelayMs,firstTextDelayMs` to `MetricsCsvPath`.

- [ ] **Step 1: Write the failing tests.** Fakes:
  - `FakeAudio`, which serves a PCM array at 1× or 10× realtime and can end early;
  - `FakeBackend`, scripted per call (text, language, delay, fail), which records the `InferenceOptions` of each call.

  Tests:
  - `committed lines in order with no lost speech`: 5 speech blocks, each answered `"line N"`. The store holds `line 1` … `line 5` in order, and `Stop(10000)` returns true.
  - `partials shown while speaking then replaced`: one 6 s speech block, with the backend taking 200 ms. At least 3 partial calls happen before the commit. `store.Partial` is non-empty during speech and `""` after the commit.
  - `slow backend never drops commits`: the backend takes 4 s per call and there are 8 short utterances. All 8 lines are committed, and the partial calls are fewer than 2.
  - `auto locks after three agreeing commits`: the backend reports `tagalog` 3 times. `LockedLanguage == "tl"`, `LanguageLabel` starts with `Taglish`, and later calls send `Language == "tl"`.
  - `language switch applies to next request`: `SetLanguageMode("en")` mid-stream. The next recorded `Language` is `en`.
  - `hallucinations and repetition loops are not committed` (Review Focus 5):
    - a silent-ish clip (RMS 0.003) answered `Thank you for watching.` stores nothing;
    - `ang ang ang ang ang ang ang ang ito` is stored as `ang ang ang ito`.
  - `live transcriber stops cleanly when audio source ends early` (Review Focus 1): the audio ends mid-utterance. `Stop(10000)` returns within 11 s, the last utterance is committed, and the thread has exited.
  - `failed commit is marked not skipped`: the backend fails twice on utterance 2. The store contains the `[hindi ma-transcribe ang bahaging ito]` line between line 1 and line 3.
  - `drain timeout reports incomplete`: the backend takes 5 s and there are 4 queued commits. `Stop(2000)` returns false within 3 s.
- [ ] **Step 2: Run the tests and check they fail.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests.** Expected: all PASS. Run 3 times in a row; there must be no flaky failures.
- [ ] **Step 5: Rebuild and commit.** Message: "Add LiveTranscriber orchestrator".

### Task 8: UI: engine lifecycle, live feed, Stop sequence, fallback

**Files:**
- Modify: `resources/Transcriber-UI.ps1`
  - New top-level functions after `Build-WhisperArgs`.
  - Record handler at lines 2700-2906.
  - `$liveTimer` at lines 2638-2695.
  - `$txtLiveFeed` construction at lines 1980-1991.
  - FormClosing at lines 3149-3185.
- Test:
  - `tests/Test-LiveUi.ps1` (new). It extracts top-level functions the way `Test-AppCore.ps1` lines 1-10 do.
  - `tests/Test-Layout.ps1` (must stay green).
  - Both smoke harnesses.

**Interfaces:**
- Consumes: Tasks 3–7.
- Produces, as top-level functions:
  - `Get-FreeLoopbackPort` → `[int]`.
  - `Get-LiveServerArgs -ModelPath -VadPath -Port -Threads` → `[string]`.
    - It returns exactly `-m <model> --host 127.0.0.1 --port <p> -t <n> -bs 1 -bo 1 -vm <vad> -nlp`, quoted with `ConvertTo-CmdArg`.
  - `Start-LiveEngine -Model -Language -Vocabulary -SessionDir` → `$true` for the server engine, `$false` for the fallback.
    - It starts the server through `Start-Child`.
    - It polls `IsHealthy` every 250 ms for up to 15 s, without blocking capture (WinForms timer state machine; no `DoEvents` loop).
    - On failure it retries once on a new port, then falls back.
  - `Stop-LiveEngine -DrainMs 10000`.
- New state:
  - `$script:liveServer` (`ProcRunner`)
  - `$script:liveClient`
  - `$script:liveTranscriber`
  - `$script:liveStore`
  - `$script:liveEngine` (`'server'`, `'fallback'` or `''`)
  - `$script:liveSessionDir`
  - `$script:liveServerRestarts`
- `$txtLiveFeed` becomes a `System.Windows.Forms.RichTextBox`. It keeps the same name, location, anchor, font and read-only setting. Committed lines use `$Theme.Ink`; the partial line uses `$Theme.InkMuted`.
- A new `$feedTimer` runs every 150 ms. When `$script:liveStore.Version` has changed, it:
  - appends the new committed lines;
  - redraws the partial as the last line;
  - updates `$lblStreamInfo` to `● <engine> · lang: <label> · delay ~N s`, coloured amber above 5 s and red above 15 s;
  - copies `LiveTranscriber.LanguageLabel` into `LiveStore.SetLanguageLabel` when it changes;
  - calls `UpdateStatus` at most once per second.
- While the server is loading, `$pillLive` shows `LOADING MODEL` (tone `busy`). Capture is already running, and the backlog is transcribed once the server is ready. When it is ready, the pill switches to `RECORDING`.
- The session folder and `LiveStore` are created at Start, right after `StartRecording` succeeds. The session folder is `<dest>\Recording_<same stamp as masterWav>_live`.
- Server death:
  - `HasExited` while recording leads to one restart.
  - A second death, or `ConsecutiveFailures ≥ 3`, switches to the fallback.
  - `$lblStreamInfo` then shows `Live engine: basic (mas mabagal)`.
- The fallback is the existing chunk path in `$liveTimer`, kept as it is. In addition:
  - it uses the locked language instead of `auto`;
  - it calls `$script:liveStore.Commit(...)` instead of only `Add-Line`.
- The Stop sequence is spec §5.3 step by step: `StopRecording` → `Stop-LiveEngine` (`liveTranscriber.Stop(10000)`, then kill the server) → if not drained, `liveStore.Finish` with the note `Natapos ang live transcript sa <HH:mm:ss>; nasa final transcript ang kabuuan.` → the existing final pass → `liveStore.Finish(<final transcript path>)`.

- [ ] **Step 1: Write the failing tests in `Test-LiveUi.ps1`.**
  - `server args are exact and quoted`: a model path with a space and 日本語 gives the expected string.
  - `free port is bindable`.
  - `server start retries once then falls back` (Review Focus 4):
    - Substitute `Start-Child` with a stub that returns a runner which exits at once.
    - `Start-LiveEngine` returns `$false` after exactly 2 start attempts.
    - `$script:liveEngine -eq 'fallback'`.
  - `healthy fake server selects server engine`: with `FakeWhisperServer` from Task 5 and a stubbed `Start-Child`, the function returns `$true`.
- [ ] **Step 2: Run the tests and check they fail.** Run `powershell -NoProfile -STA -File .\tests\Test-LiveUi.ps1`.
- [ ] **Step 3: Implement the functions, the RichTextBox feed, `$feedTimer`, and the engine wiring** in the record start, stop and FormClosing handlers.
  - Update the smoke harnesses wherever they read `$txtLiveFeed.Text`; RichTextBox `.Text` keeps working.
- [ ] **Step 4: Run the tests.** Run `Test-LiveUi.ps1`, `Test-Layout.ps1`, `Test-AppCore.ps1`, `Test-ProcessDiagnostics.ps1`, `.\Build.ps1 -Test`, `Run-Smoke.ps1` and `Run-Recording-Smoke.ps1`. Expected: all PASS.
- [ ] **Step 5: Run it by hand.** Install the build. Record 2 minutes of a Taglish YouTube video through system audio. Expected:
  - gray text appears within about 2–3 s of speech;
  - lines commit on pauses;
  - `<SaveFolder>\Recording_<stamp>_live\transcript.md` grows while recording.
- [ ] **Step 6: Commit.** Message: "Run live transcription on a resident whisper-server".

### Task 9: Language modes and final-pass language

**Files:**
- Modify: `resources/Transcriber-UI.ps1`
  - `$cmbLang` items at line 1935
  - `Get-LangCode` at 2169
  - `Resolve-Language` at 2189
  - `Format-Transcript` at 2292
  - the final-pass headers at ~2865 and ~3014
  - the settings at 1163-1180 and 3171-3182
- Test: `tests/Test-AppCore.ps1`, `tests/Test-LiveUi.ps1`

**Interfaces:**
- `$cmbLang` items: `Auto detect (lock)`, `Taglish (Tagalog + English)`, `Filipino / Tagalog`, `English`, `Spanish`, `Japanese`, `Chinese`, `Korean`.
  - `$cmbFileLang` keeps its current items.
- `Get-LangCode` returns `auto`, `taglish`, `tl`, `en`, `es`, `ja`, `zh` or `ko`.
- `Resolve-Language -Model -Requested`: a `.en` model gives `en`; `taglish` gives `tl`; anything else is passed through.
  - This is used for whisper-cli (final pass and fallback).
- `Settings.Language` is loaded into `$cmbLang` at startup and saved on close.
- Changing `$cmbLang` while recording calls `$script:liveTranscriber.SetLanguageMode(...)`.
- `Format-Transcript` adds a `Language` property to its result. It is read from `result.language` in the whisper JSON when present, otherwise `''`.
- The final pass passes `-l <locked or selected language>`. Its header line `Language:` shows the detected language plus `(live: <LanguageLabel>)`.

- [ ] **Step 1: Write the failing tests.**
  - `Resolve-Language maps taglish to tl and keeps .en forcing`.
  - `Format-Transcript reports detected language`: a fixture JSON with `"result":{"language":"tl"}` gives `$res.Language -eq 'tl'`.
  - `language setting round-trips through settings`: `Export-AppSettings`, then `Import-AppSettings`, with `Language='taglish'`.
- [ ] **Step 2: Run the tests and check they fail.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `Test-AppCore.ps1`, `Test-LiveUi.ps1`, `Test-Layout.ps1` and both smoke harnesses. Expected: PASS.
- [ ] **Step 5: Rebuild and commit.** Message: "Add Taglish and lock-after-detect language modes".

### Task 10: Copy for AI, Copy audio, global hotkey

**Files:**
- Modify: `resources/Transcriber-UI.ps1`
  - The feed card bottom row at lines ~1993-1995.
  - The second Add-Type block (create it in this task if Task 11 has not yet).
  - Settings.
- Test: `tests/Test-LiveUi.ps1`, `tests/Test-Layout.ps1`

**Interfaces:**
- Consumes: `LiveFormat.ForAi` and `LiveStore` (Task 6), `CoreAudio.SnapshotRange` (Task 3).
- Produces:
  - **Bottom row of the feed card.**
    - `$btnRecord` narrows to 40% of the width.
    - `$btnCopyAi` (`New-AppButton`, Primary) with text `Copy for AI (5 min) ▾`; its `ContextMenuStrip` offers `Buong meeting`, `Huling 5 min` and `Huling 15 min`.
    - `$btnSnapshot`, text `📷 Snapshot`.
    - `$btnCopyAudio`, text `Copy audio`.
    - All of them are anchored `Left,Right,Bottom` or `Right,Bottom`, below the log, so the `Test-Layout.ps1` rules still hold.
  - **`Copy-ForAi -Minutes <int>`** → `[string]` status message.
    - It puts the text (and the latest snapshot image when one exists) on the clipboard with `Clipboard.SetDataObject($data, $true, 5, 100)`.
    - On `ExternalException` it returns `Clipboard busy, subukan ulit`.
    - It works while recording, and after Stop on the last session.
  - **`Copy-LiveAudio -Minutes <int>`**.
    - It writes `<sessionDir>\audio_last<N>min_<HHmmss>.wav` (N=0 gives `audio_full_<HHmmss>.wav`) through `SnapshotRange`.
    - It then calls `Clipboard.SetFileDropList`.
  - **`Show-Toast -Text`**: a borderless label over the feed card for 2.5 s.
  - **Global hotkey.** In the second Add-Type block: `ScreenTools.HotkeyWindow : NativeWindow`, with `bool Register(int id, uint modifiers, uint vk)`, `int TakePresses()` and `Dispose()`.
    - `$feedTimer` polls `TakePresses()` and calls `Copy-ForAi` with the last-used range.
    - If `Register` returns false, the toast says `Ctrl+Alt+C ginagamit na ng ibang app`.
  - **Setting** `CopyMinutes` (int, 0 = whole meeting, default 5).

- [ ] **Step 1: Write the failing tests.**
  - `Copy for AI places golden text on clipboard`:
    - Set up a store from the Task 6 fixture.
    - The clipboard text equals `LiveFormat.ForAi(...)` for 5 minutes, and contains `(ongoing — maaaring magbago)`.
  - `Copy for AI reports busy clipboard instead of throwing` (Review Focus 3):
    - Hold the clipboard open from another thread with `OpenClipboard` P/Invoke for 2 s.
    - The function returns `Clipboard busy, subukan ulit` and does not throw.
  - `Copy audio writes a valid wav and file drop`: `Clipboard.GetFileDropList()[0]` exists and starts with `RIFF`.
  - Layout: `Test-Layout.ps1` still passes. Add a check that `$btnCopyAi` lies inside `$cardFeed` and below `$txtLiveFeed`.
- [ ] **Step 2: Run the tests and check they fail.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests and Test-Layout.** Expected: PASS.
- [ ] **Step 5: Check by hand.** Paste into claude.ai, ChatGPT web, and the Claude desktop app, with a snapshot present. If any of them drops the text, switch `Copy-ForAi` to text only, as spec §5.6 allows, and note this in the commit message.
- [ ] **Step 6: Rebuild and commit.** Message: "Add Copy for AI, Copy audio and Ctrl+Alt+C".

### Task 11: Snapshots

**Files:**
- Modify: `resources/Transcriber-UI.ps1`
  - The second Add-Type block, namespace `ScreenTools`.
  - The Audio Sources card at line 1880. The card grows; shift `$cardRec` and `$cardFeed` down by the same amount.
  - Settings.
- Test: `tests/Test-Snapshots.ps1` (new; it compiles the second block), `tests/Test-Layout.ps1`

**Interfaces:**
- Produces:

```csharp
namespace ScreenTools {
  public sealed class WindowInfo { public IntPtr Handle; public string Title; public string ExeName; }
  public static class ScreenCapture {
    public static WindowInfo[] ListWindows();                      // visible, titled, non-tool, not our own
    public static Bitmap CaptureWindow(IntPtr hwnd);               // PrintWindow PW_RENDERFULLCONTENT; null if gone
    public static Bitmap CaptureMonitor(int index);                // Screen.AllScreens[index]
    public static bool IsMostlyBlack(Bitmap b);                    // >98% of 1000 sampled pixels below luma 8
    public static byte[] Thumb(Bitmap b);                          // 64x36 grayscale
    public static double ThumbDiff(byte[] a, byte[] b);            // mean abs diff 0..255
    public static void SaveJpeg(Bitmap b, string path, int maxWidth, long quality);  // 1600, 80
  }
}
```

- **Controls.**
  - `$chkSnap`: `Snapshots`; Settings `UseSnapshots`, default `$true`.
  - `$cmbSnapTarget`: `Main monitor`, `Monitor 2…`, then one entry per window as `<Title> — <exe>`. Settings `SnapshotTarget` stores the exe name plus title, or `monitor:<n>`.
  - The header indicator `📷 capturing <target>` is shown in `$lblStreamInfo` while active.
- **`$snapTimer`** (5 s) during recording:
  - capture;
  - if the window capture is black, fall back to a one-frame FFmpeg `gfxcapture=window_title=<escaped regex>`;
  - save to `snapshots\snap_<HHmmss>.jpg` when `ThumbDiff > 6.0`, or when 120 s have passed since the last save;
  - pass the path to `UpdateStatus`.
- **`$btnSnapshot`** saves one now, copies the image to the clipboard, and shows a toast.

- [ ] **Step 1: Write the failing tests.**
  - `thumb diff detects change`: two bitmaps with different fills give a diff > 6, and identical bitmaps give a diff < 0.5.
  - `black detection`.
  - `monitor capture saves jpeg at 1600 wide`.
  - `list windows includes a test form`: show a `Form` titled `ATS-SNAP-TEST`. It is listed, and `CaptureWindow` returns a non-null bitmap that is not black.
  - Layout: `Test-Layout.ps1` passes, with the new card heights and no overlaps.
- [ ] **Step 2: Run the tests and check they fail.** Run `powershell -NoProfile -STA -File .\tests\Test-Snapshots.ps1`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests.** Expected: PASS.
- [ ] **Step 5: Rebuild and commit.** Message: "Add window and monitor snapshots".

### Task 12: Optional screen recording

**Files:**
- Modify: `resources/Transcriber-UI.ps1`
  - `ProcRunner`: add `StartWithInput` and `WriteInput`.
  - Audio Sources card: `$chkScreenRec`.
  - Record start and stop.
  - Settings `RecordScreen`, default `$false`.
- Test: `tests/Test-ScreenRecord.ps1` (new; uses the bundled ffmpeg from the install dir or from PATH), `tests/Test-AudioCore.ps1`

**Interfaces:**
- `ProcRunner.StartWithInput(string exe, string args, string workDir)`: like `Start(..., true)`, plus a redirected stdin. Then `bool WriteInput(string text)`.
- `Get-ScreenEncoder` → the first encoder in the Global Constraints order that encodes 0.1 s of `-f lavfi -i color=c=black:s=320x240:d=0.1` to `-f null -` with exit code 0. Cached in `$script:screenEncoder`.
- `Get-ScreenRecordArgs -Target -Encoder -OutPath` → `[string]`.
  - Monitor: `-f lavfi -i ddagrab=output_idx=<n>:framerate=5,hwdownload,format=bgra`.
  - Window: `-f lavfi -i gfxcapture=window_title=<regex>:max_framerate=5,hwdownload,format=bgra`.
  - Then `-c:v <encoder>` plus quality options, written to `<OutPath>` (`.mkv`).
- `Join-ScreenAndAudio -Video -Audio -OffsetSeconds -OutPath` uses `-c:v copy -c:a aac`. The offset is `(screenStartUtc − CoreAudio.RecordingStartUtc)` and is applied to the audio input.
- On Stop: `WriteInput('q')`, wait up to 5 s (kill after that), then mux to `Recording_<stamp>.mp4`. Delete the mkv only when the mux succeeds.
- While recording the screen, if `DelaySeconds > 15` the toast says once: `Bumabagal ang transcription — subukang i-off ang screen recording.`

- [ ] **Step 1: Write the failing tests.**
  - `ProcRunner stdin quits ffmpeg gracefully`: ffmpeg encodes `testsrc` to mkv with `-t 60`. `WriteInput('q')` makes it exit within 5 s with exit code 0, and the mkv is playable (`ffmpeg -i` shows a Video stream).
  - `encoder probe returns a usable encoder`: the result is in the allowed list.
  - `mux joins video and wav`: a 2 s testsrc mkv plus a 2 s WAV give an mp4 whose `ffmpeg -i` output lists both a Video and an Audio stream.
  - `Test-AudioCore.ps1` still compiles and passes (ProcRunner is reflected there).
- [ ] **Step 2: Run the tests and check they fail.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests.** Expected: PASS.
- [ ] **Step 5: Check by hand.** Record a 1-minute meeting with the screen on. Expected: the mp4 plays, audio and video stay in sync within about 0.5 s, and the live delay is shown honestly.
- [ ] **Step 6: Rebuild and commit.** Message: "Add optional low-fps screen recording".

### Task 13: MCP server mode and the Connect dialog

**Files:**
- Create: `src/LiveSession.cs` (reads the session folder, formats text, writes audio clips), `src/McpServer.cs`
- Modify:
  - `src/Program.cs`: handle `--mcp` as the first thing in `Main`, before `DesktopIdentity.Apply`, the visual styles and `Catalog.Embedded`, and with no MessageBox.
  - `Build.ps1`: add `/reference:System.Web.Extensions.dll`.
  - `resources/Transcriber-UI.ps1`: a `Connect AI agent` link button in the header next to `$btnManageModels`, opening a dialog.
- Test: `tests/McpTests.cs` (new `TestMcp()`, wired into `Tests.cs` for `all` and `mcp`)

**Interfaces:**
- Consumes: the session folder layout and the golden fixtures from Task 6.
- Produces:

```csharp
namespace AITranscriberInstaller {
  public static class LiveSession {
    public static string ResolveSessionDir(string pointerPath);           // null if none
    public static string FormatForAi(string sessionDir, int lastMinutes, DateTime nowLocal);  // identical output to LiveFormat.ForAi
    public static string LatestSnapshot(string sessionDir);               // path or null
    public static string WriteAudioClip(string sessionDir, int lastMinutes); // reads master WAV (FileShare.ReadWrite), returns new WAV path
    public static string DefaultPointerPath();                            // %LOCALAPPDATA%\AITranscriberStudio\current-session.json
  }
  public static class McpServer {
    public static void Run(TextReader input, TextWriter output, string pointerPath);   // newline-delimited JSON-RPC until EOF
    public static string Handle(string requestLine, string pointerPath);               // null for notifications
  }
}
```

- **How `FormatForAi` rebuilds a line's DateTime:**
  - Start from `status.json` `sessionStart`.
  - Read each `[HH:mm:ss]`.
  - Add one day every time the time of day goes down (crossing midnight).
  - Use `status.json` `partial` and the time `updated` for the ongoing line.
- **Methods.**
  - `initialize` returns `protocolVersion`: the client's version if it is one of `2024-11-05`, `2025-03-26`, `2025-06-18`, `2025-11-25`, `2026-07-28`; otherwise `2026-07-28`. Also `capabilities.tools`, and `serverInfo{name:"ai-transcriber",version:"1.3.0"}`.
  - `notifications/initialized` gets no reply.
  - `ping`, `tools/list` and `tools/call` are supported.
  - Any other method returns error -32601.
  - Requests work without `initialize` too (stateless).
- **Tools.**
  - `get_live_transcript` with `{last_minutes?: integer ≥ 0}`; 0 or missing means the whole session.
  - `get_session_info`: the raw `status.json` text.
  - `get_latest_snapshot`: `{type:"image", data:<base64>, mimeType:"image/jpeg"}`, or text `Wala pang snapshot`.
  - `get_audio_clip` with `{last_minutes: integer ≥ 1}`: text giving the WAV path and its duration.
  - When no session exists: text `Walang naka-record na session pa.`
- **Errors** are JSON-RPC errors or results with `isError: true`. Nothing ever goes to a dialog. Diagnostics go to stderr only.
- **The Connect dialog** shows two read-only text boxes, each with a Copy button:
  - `claude mcp add ai-transcriber -- "<install dir>\AITranscriber.exe" --mcp`
  - the Codex `config.toml` block:

    ```toml
    [mcp_servers.ai-transcriber]
    command = '<install dir>\AITranscriber.exe'
    args = ["--mcp"]
    ```

- [ ] **Step 1: Write the failing tests in `McpTests.cs`.**
  - `mcp transcript matches golden`: `FormatForAi(fixture, 5, 14:41:05)` equals `expected-last5.md`. Same for `expected-all.md` with 0.
  - `mcp initialize negotiates version`, `tools/list names four tools`, `unknown method -32601`, `notification gets no reply`.
  - `mcp transcript crosses midnight`: lines at 23:59:50 and 00:00:10 both count as being within the last 5 min at 00:01:00.
  - `mcp audio clip while recording`: the fixture master WAV has a zero header and 70 s of data. `get_audio_clip(1)` writes a valid 60 s WAV.
  - `mcp no session`: a missing pointer file gives `Walang naka-record na session pa.`
  - `mcp over real process pipes`:
    - Copy `build\AI-Transcriber-Setup.exe` to `<temp>\AITranscriber.exe`.
    - Start it with `--mcp` and redirected stdin and stdout, with env `ATS_MCP_POINTER=<fixture pointer>`. `Main` honours this variable for tests only.
    - Send `initialize` and `tools/list`, one line each. Both responses arrive within 5 s.
    - Closing stdin makes the process exit with code 0.
    - This proves stdio works on the GUI-subsystem exe (spec §5.9). If it fails, follow the spec's companion-exe fallback and stop to report it.
- [ ] **Step 2: Run the tests and check they fail.** Run `.\Build.ps1; .\build\InstallerTests.exe mcp`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests.** Run `.\build\InstallerTests.exe all`. Expected: `RESULT … passed`.
- [ ] **Step 5: Check by hand.** Run `claude mcp add ai-transcriber -- "<install>\AITranscriber.exe" --mcp`. Then, during a recording, ask Claude Code: "Basahin mo ang huling 5 minuto ng meeting". Expected: it calls `get_live_transcript` and quotes the recent lines.
- [ ] **Step 6: Rebuild and commit.** Message: "Add MCP server mode for live transcript handoff".

### Task 14: Setup and uninstall end running MCP processes

**Files:**
- Modify:
  - `src/WindowsIntegration.cs`: new `EndMcpProcesses`; call it in `UninstallWorker` before `RemoveOwnedFiles`.
  - `src/InstallEngine.cs`: call it before `Preflight` when `setup` is true.
- Test: `tests/WindowsTests.cs`

**Interfaces:**
- `public static int EndMcpProcesses(string directory)`
  - Uses WMI (`System.Management`, already referenced) on `Win32_Process`, matching `ExecutablePath` equal to `<directory>\AITranscriber.exe` (case-insensitive, full path) and a `CommandLine` containing ` --mcp`.
  - Kills each match and waits up to 3 s per process.
  - Returns how many were ended.
  - It never touches processes from another directory, or ones without `--mcp`.

- [ ] **Step 1: Write the failing tests.**
  - `mcp processes in install dir are ended`:
    - Copy `%WINDIR%\System32\cmd.exe` to `<temp dir>\AITranscriber.exe`.
    - Start it as `/k rem --mcp` with stdin redirected and kept open.
    - `EndMcpProcesses(<temp dir>)` returns 1, and the process has exited.
  - `non-mcp and other-folder processes are untouched`: the same copy started as `/k rem other`, plus a second copy in another folder started with `--mcp`. Both are still running afterwards; clean them up in `finally`.
- [ ] **Step 2: Run the tests and check they fail.**
- [ ] **Step 3: Implement and wire it in.**
- [ ] **Step 4: Run** `.\build\InstallerTests.exe all`. Expected: PASS.
- [ ] **Step 5: Commit.** Message: "End running MCP servers before repair, upgrade or uninstall".

### Task 15: Full verification and acceptance

**Files:**
- Modify: `README.md`. Add a short "Live mode and AI handoff" section: the hotkey, the session folder, and the `claude mcp add` command.

- [ ] **Step 1: Run the full suite.**
  - `.\Build.ps1 -Test`
  - `.\build\InstallerTests.exe all`
  - `Test-Catalog.ps1`, `Test-AppCore.ps1`, `Test-AudioCore.ps1`, `Test-CaptureFailure.ps1`, `Test-ProcessDiagnostics.ps1`, `Test-PackageIcons.ps1`
  - With `-STA`: `Test-Layout.ps1`, `Test-LiveEngine.ps1`, `Test-LiveUi.ps1`, `Test-Snapshots.ps1`, `Test-ScreenRecord.ps1`
  - `.\build\InstallerTests.exe --smoke-small`, `Run-Smoke.ps1`, `Run-Recording-Smoke.ps1`

  Expected: every one reports PASS or exit code 0. Paste the summary lines into the PR description.
- [ ] **Step 2: Upgrade over v1.2.1.** Install the new setup over the existing v1.2.1 install in the same folder. Expected: it succeeds, `whisper-server.exe` and the VAD model are present, the old models are kept, and the app opens.
- [ ] **Step 3: Owner acceptance on the owner's PC** (spec §6). Use the small model, a real 10+ minute Taglish meeting or recording, and screen recording off.
  - From `live-metrics.csv`: median commit delay ≤ 2 s, 95th percentile ≤ 4 s, and median first-text delay ≤ 2.5 s.
  - Compare the live transcript with the final transcript: no missing passages and no language flipping.
  - Copy for AI pastes into claude.ai, ChatGPT and Claude Code. The MCP tools work mid-meeting.
  - Then repeat 3 minutes with screen recording on. The delay is shown honestly.
- [ ] **Step 4: Commit the README.** Then hand off with superpowers:finishing-a-development-branch.
