# Runtime notes (Task 1, 2026-12-11)

Facts verified against whisper.cpp b5454 `whisper-server.exe` on Windows 11.

## Decision

**No bump: keep whisper.cpp b5454.** Steps 5 and 6 succeeded (per-request `language`, `audio_ctx`, `vad`, `prompt` accepted; HTTP 200; JSON as expected).

## Whisper zip pin (unchanged, from resources/dependencies.json)

- URL: https://github.com/ggml-org/whisper.cpp/releases/download/b5454/whisper-bin-x64.zip
- SHA256: `6ba69e3482d7826214f90a6a9c84ca07782aec1e1d0c6a7c30c994fd5d816ccb` (verified, matches)
- Size: 8,928,640 bytes (matches `DownloadBytes`)

## Zip entries (all under a `Release/` folder inside the zip; length in bytes)

bench.exe 27648; command.exe 27648; ggml-base.dll 693248; ggml-cpu-alderlake.dll 1009664; ggml-cpu-cannonlake.dll 1049600;
ggml-cpu-cascadelake.dll 1061376; ggml-cpu-haswell.dll 1010688; ggml-cpu-icelake.dll 1061376; ggml-cpu-sandybridge.dll 1026560;
ggml-cpu-skylakex.dll 1049600; ggml-cpu-sse42.dll 862720; ggml-cpu-x64.dll 866816; ggml.dll 62464; llama.dll 2755072;
main.exe 27648; parakeet-cli.exe 372224; parakeet-quantize.exe 102912; parakeet.dll 582144; SDL2.dll 2500096; stream.exe 27648;
test-common-utf8.exe 324608; test-parakeet-full-diffusion.exe 369664; test-parakeet-full-gb1.exe 366080;
test-parakeet-full-jfk.exe 366080; test-parakeet.exe 354816; test-vad-full.exe 355840; test-vad.exe 354304;
test-whisper-buffer-loader.exe 11264; test-whisper-lang-detect-abort.exe 13312; test-whisper-zero-samples.exe 11776;
wchess.exe 178688; whisper-bench.exe 20480; whisper-cli.exe 479744; whisper-command.exe 176640; whisper-lsp.exe 180736;
whisper-quantize.exe 111616; **whisper-server.exe 726016**; whisper-stream.exe 378368; whisper-talk-llama.exe 457728;
whisper-vad-speech-segments.exe 362496; whisper.dll 1370112.

`whisper-server.exe` is present. whisper.dll (1,370,112) and ggml*.dll sizes equal the installed copy's.
Note the entries sit in `Release/`, not at the zip root: the installer's extraction must account for that (or flatten).

## whisper-server.exe DLL imports (PE import table)

whisper.dll, WS2_32.dll, ggml.dll, KERNEL32.dll, MSVCP140.dll, VCRUNTIME140.dll, VCRUNTIME140_1.dll, and the
api-ms-win-crt-* set (stdio, filesystem, runtime, heap, math, convert, environment, string, time, locale, utility).
No delay-load imports. **No SDL2.dll.** The VC runtime (MSVCP140 / VCRUNTIME140 / VCRUNTIME140_1) is required on the machine.
(ggml-base.dll and the ggml-cpu-*.dll backends load at runtime via `load_backend`.)

## VAD model pin

- Repo: huggingface.co/ggml-org/whisper-vad, resolved commit `9ffd54a1e1ee413ddf265af9913beaf518d1639b` (via /api/models, 2026-12-11)
- File list at that commit: ggml-silero-v5.1.2.bin, ggml-silero-v6.2.0.bin (plus .gitattributes, README.md)
- URL: https://huggingface.co/ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b/ggml-silero-v6.2.0.bin
- SHA256: `2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987`
- Size: 885,098 bytes

## Server command used

`whisper-server.exe -m <installed ggml-small.bin> --host 127.0.0.1 --port 18080 -t 6 -bs 1 -bo 1 -vm <ggml-silero-v6.2.0.bin> -nlp`

- `GET /health` -> HTTP 200 `{"status":"ok"}` on the first poll (the listener only opens after the model has loaded).
- Relevant `--help` flags: `-t`, `-p`, `-bo`, `-bs`, `-ac/--audio-ctx`, `-l/--language` (`auto` allowed), `--prompt`, `--carry-initial-prompt`,
  `-m`, `--host`, `--port`, `--inference-path` (default `/inference`), `--request-path`, `--convert` (needs ffmpeg), `-nfa/-fa`,
  `-sns`, `-nth`, `-nlp/--no-language-probabilities`, `--vad`, `-vm/--vad-model`, `-vt`, `-vspd`, `-vsd`, `-vmsd`, `-vp`, `-vo`.
  Server-level `--vad` is a startup default; the per-request `vad=true` field enabled VAD without it.

## Confirmed request fields (POST /inference, multipart/form-data)

`file` (16 kHz mono WAV), `response_format=verbose_json`, `language` (`tl` and `auto` both accepted), `audio_ctx=564`, `vad=true`, `prompt=test`.
All accepted with HTTP 200. Server log confirmed `lang = tl` / `lang = auto` per request and VAD running per request
(speech segments detected, audio reduced 114560 -> 99840 samples). `audio_ctx` was accepted without error (not echoed in the log).
Latency for a 7.2 s clip on small model, 6 threads: about 1.0 s including VAD.

## Response shape (verbose_json) - fixture: tests/fixtures/whisper-server/verbose-tl.json

Top-level keys: `task` ("transcribe"), `language`, `duration` (seconds, float), `text`, `segments`.
- `language` is the **full lowercase name**, not a code: `"tagalog"` for `language=tl`; `"english"` for `language=auto` (log: auto-detected en, p=0.9979).
- `text` begins with a leading space and ends with `\n`; segment `text` also has a leading space.
- Segment keys: `id`, `text`, `start`, `end`, `tokens` (int array), `words`, `temperature`, `avg_logprob`, `no_speech_prob`.
- `words` entries: `word`, `start`, `end`, `t_dtw` (-1), `probability`.
- With `-nlp` there is no `language_probabilities` in the output; no `detected_language` fields.
- Segment timestamps are mapped back to original audio time when VAD is on.

Fixture caveat: the WAV was synthesized with System.Speech (English voice reading Taglish), so the text is not accurate Tagalog; the fixture
only represents the response shape.

## language=auto

POST of the same WAV with `language=auto` returned HTTP 200 and `"language":"english"` (full name of the detected language).
