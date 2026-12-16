# AI Transcriber Studio

AI Transcriber Studio is a Windows desktop app for local transcription (optional Cloud for live text) with Whisper. Record your microphone, system audio, or both. You can also transcribe an existing audio file.

## Install

1. Open **Releases** and download `AI-Transcriber-Setup.exe`.
2. Run setup on a Windows 10 (version 1903 or later) or Windows 11 PC with a 64-bit Intel or AMD processor. Choose the installation folder and a Whisper model.
3. Open **AI Transcriber Studio** from Start. Use **Settings** > **Models** > **Download / Manage Models** to add models later.

Setup needs internet access to fetch dependencies and your chosen model. Transcription runs on your computer after the downloads finish, unless you choose Cloud for a recording (see below). This release's installer is unsigned. You can compare its SHA-256 with the checksum on the release page:

```powershell
Get-FileHash .\AI-Transcriber-Setup.exe -Algorithm SHA256
```

## Live mode and AI handoff

While you record, the app shows realtime text in the live transcript. In the ongoing line, the settled words show in grey and the rest in lighter italic; the line turns black once it is committed on a pause. The language box on the control bar starts on **Taglish**, the default for Filipino meetings that mix Tagalog and English. It also offers Tagalog, English and Auto. **Settings** > **Language and Vocabulary** sets the default language (`Taglish (Tagalog + English)` unless you change it). If the live engine cannot start, the app switches to a basic, slower engine automatically.

The lag pill on the control bar shows how far the newest text trails the audio, for example `Live · 1.8 s`. It is green below 5 s, amber from 5 to 15 s, and red above 15 s. If the lag stays above 15 s for 20 seconds, a banner under the control bar says `Live is falling behind (X s).` and suggests a fix: **Switch to Small Now** when the realtime model is heavier than Small, **Open Settings** when a Cloud key is saved, or "Close other heavy apps, or lower Live Threads." The banner hides once the lag stays below 5 s for 10 seconds, or when you close it with ×.

Each recording gets a session folder, `<Save folder>\Recording_<stamp>_live\`. It holds `transcript.md` (it grows while you record), `status.json`, `snapshots\`, and the audio clips you copy. The pointer `%LOCALAPPDATA%\AITranscriberStudio\current-session.json` tells tools which session is current.

- **Copy for AI** puts the live transcript (and the newest snapshot, if any) on the clipboard. Use the ▾ arrow to choose the whole meeting, the last 5 minutes, or the last 15 minutes. The global hotkey **Ctrl+Alt+C** does the same while another app is in front.
- **Copy Audio** saves a WAV of part of the meeting into the session folder and copies the file. There are three ways to choose the part:
  - the **Copy Audio ▾** menu: Last 1 min, Last 5 min, Last 10 min, Last 30 min, or Whole Meeting (the button remembers your last choice);
  - **Choose a Time Range** in the same menu opens a dialog with a timeline, **From** and **To** fields, **Whole Meeting** and **Copy**;
  - select lines in the transcript, then click **Copy Audio of Selection** in the small bar or the right-click menu. **Copy Text** copies the selected lines as text.
- **Snapshot** captures the screen or window you picked.
- Optional screen recording is off by default. When it is on, the app also saves `Recording_<stamp>.mp4` next to the audio. Over a long meeting the sound in the mp4 can drift a few hundred milliseconds from the picture, because the audio follows the capture device's clock.

After **Stop**, the Finished panel (`✓ Recording Finished · <length>`) appears above the transcript while the final transcript is made in the background. Type a **Name:** (it starts as `Meeting <date> <time>`), choose **Save To:** with **Change**, and click **Save Here**. The app moves the recording to `<folder>\<name>.wav`, `<name> - Transcript.txt`, `<name> - Screen.mp4` (if you recorded the screen) and the session folder `<name> - Live\`. It never overwrites a file; it adds ` (2)`, ` (3)` and so on instead. If the final transcript is not ready yet, the panel says "Will Save After the Final Transcript" and the move waits for it. If you never click **Save Here**, the files stay where they were recorded. You can press **Record** again while the earlier final transcript is still being made: it pauses while you record, and the earlier meeting stays under **Finished Meetings (N)**.

### Cloud (optional, paid)

The live text is made on your PC by default. **Settings** > **Live Engine** also offers **Cloud – Soniox (Paid, Faster)**, which needs your own Soniox API key. The key is saved for your Windows account only (DPAPI) and is never written to settings or logs. A key you type is saved when you turn Cloud on, when **Test** says it works, or when you press **Record** and choose **Yes, Cloud**, so a new key replaces the old one even while Cloud is already selected. The first time you turn Cloud on, the app explains that the meeting audio is sent to Soniox over the internet, at about $0.12 per hour billed to your own Soniox account, and that you should ask the people in the meeting for permission. Cloud never stays on by itself: the choice goes back to **Local (Free, on This PC)** every time the app starts, and every **Record** while Cloud is selected asks "Use Cloud for this recording? It is paid (about $0.12 per hour) and the meeting audio leaves this PC." with **Yes, Cloud**, **Local Instead** and **Cancel**. While Cloud records, the line above the transcript names it (`Cloud (Soniox)` and the language), the lag pill shows the running cost, for example `0.9 s · ~$0.03`, and the Finished panel shows the session's cost estimate. If the connection drops and cannot be restored, the app switches to Local for the rest of the meeting; the recording itself never depends on the network.

The **Final Pass Model** in **Settings** > **Final Transcript** can also be the optional large-v3-turbo (q5_0) model: more accurate than medium for the final transcript, but too slow for live text. Add it with **Settings** > **Models** > **Download / Manage Models**.

To let Claude Code or Codex read the live session, click **Connect AI Agent**. The dialog shows both commands with a Copy button. For Claude Code, run this once in a terminal (use your own install folder). `--scope user` makes the server available in every project; keep the quotes around `--` so PowerShell passes it on:

```powershell
claude mcp add --scope user ai-transcriber "--" "<install dir>\AITranscriber.exe" --mcp
```

For Codex, add this to `%USERPROFILE%\.codex\config.toml`:

```toml
[mcp_servers.ai-transcriber]
command = '<install dir>\AITranscriber.exe'
args = ["--mcp"]
```

Restart the agent afterwards. The server reads the session files and offers four tools: `get_live_transcript`, `get_session_info`, `get_latest_snapshot`, and `get_audio_clip`. Each `get_audio_clip` call saves the requested clip as a new WAV in the session folder.

## Build and test

Use Windows PowerShell 5.1 on Windows x64. The build uses the compiler bundled with .NET Framework. Keep the checkout path short, such as `C:\src\ats`, because some installer tests add long temporary paths beneath it.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Build.ps1 -Test
.\build\InstallerTests.exe all
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Catalog.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-LiveEngine.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-SaveAfter.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-CloudEngine.ps1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\Test-LiveUi.ps1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\Test-Layout.ps1
```

The build writes `build\AI-Transcriber-Setup.exe`. The test suite uses isolated fixtures. `Test-CloudEngine.ps1` talks to a fake Soniox server on 127.0.0.1, so it needs no key and no network. A rebuild can have a different executable checksum because of compiler metadata.

Optional download and UI smoke tests use real Whisper and FFmpeg packages. Allow more than 2 GB of free space. To run the UI smoke tests, download the [upstream JFK sample](https://raw.githubusercontent.com/ggml-org/whisper.cpp/b5454/samples/jfk.wav) separately and save it as `tests\assets\jfk.wav`.

```powershell
.\build\InstallerTests.exe --smoke-small
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\Run-Smoke.ps1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\Run-Recording-Smoke.ps1
```

The project source is available under the [MIT license](LICENSE). See the [third-party notices](resources/THIRD-PARTY-NOTICES.md) for the licenses and sources of Whisper, the model weights, FFmpeg, and the Microsoft runtime.
