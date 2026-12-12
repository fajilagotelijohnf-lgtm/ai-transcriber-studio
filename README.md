# AI Transcriber Studio

AI Transcriber Studio is a Windows desktop app for local transcription with Whisper. Record your microphone, system audio, or both. You can also transcribe an existing audio file.

## Install

1. Open **Releases** and download `AI-Transcriber-Setup.exe`.
2. Run setup on a Windows 10 (version 1903 or later) or Windows 11 PC with a 64-bit Intel or AMD processor. Choose the installation folder and a Whisper model.
3. Open **AI Transcriber Studio** from Start. Use **Download / Manage Models** to add models later.

Setup needs internet access to fetch dependencies and your chosen model. Transcription runs on your computer after the downloads finish. This release's installer is unsigned. You can compare its SHA-256 with the checksum on the release page:

```powershell
Get-FileHash .\AI-Transcriber-Setup.exe -Algorithm SHA256
```

## Live mode and AI handoff

While you record, the app shows realtime text in the live feed. Gray text is still ongoing. It turns black once it is committed on a pause. The language list includes Taglish and Auto detect (lock). If the live engine cannot start, the app switches to a basic, slower engine automatically.

Each recording gets a session folder, `<Save folder>\Recording_<stamp>_live\`. It holds `transcript.md` (it grows while you record), `status.json`, `snapshots\`, and the audio clips you copy. The pointer `%LOCALAPPDATA%\AITranscriberStudio\current-session.json` tells tools which session is current.

- **Copy for AI** puts the live transcript (and the newest snapshot, if any) on the clipboard. Use the ▾ arrow to choose the whole meeting, the last 5 minutes, or the last 15 minutes. The global hotkey **Ctrl+Alt+C** does the same while another app is in front.
- **Copy audio** saves the audio for the same range into the session folder and copies the file. **Snapshot** captures the screen or window you picked.
- Optional screen recording is off by default. When it is on, the app also saves `Recording_<stamp>.mp4` next to the audio. Over a long meeting the sound in the mp4 can drift a few hundred milliseconds from the picture, because the audio follows the capture device's clock.

To let Claude Code or Codex read the live session, click **Connect AI agent**. The dialog shows both commands with a Copy button. For Claude Code, run this once in a terminal (use your own install folder). `--scope user` makes the server available in every project; keep the quotes around `--` so PowerShell passes it on:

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
```

The build writes `build\AI-Transcriber-Setup.exe`. The test suite uses isolated fixtures. A rebuild can have a different executable checksum because of compiler metadata.

Optional download and UI smoke tests use real Whisper and FFmpeg packages. Allow more than 2 GB of free space. To run the UI smoke tests, download the [upstream JFK sample](https://raw.githubusercontent.com/ggml-org/whisper.cpp/b5454/samples/jfk.wav) separately and save it as `tests\assets\jfk.wav`.

```powershell
.\build\InstallerTests.exe --smoke-small
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\Run-Smoke.ps1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\Run-Recording-Smoke.ps1
```

The project source is available under the [MIT license](LICENSE). See the [third-party notices](resources/THIRD-PARTY-NOTICES.md) for the licenses and sources of Whisper, the model weights, FFmpeg, and the Microsoft runtime.
