# SpeakAI — local voice dictation for your Mac

Press **F19** (French) or **F18** (English) → talk → press the same key again → the text is typed
into whatever text field has focus (or copied to the clipboard if there is none).
Everything runs on-device.

| Piece | What | Where |
|---|---|---|
| Menu-bar app | hotkeys, mic capture, Dynamic-Island UI, text insertion, settings | `app/` (Swift) → `build/SpeakAI.app` |
| Inference server | Whisper large-v3-turbo (MLX) + Qwen3-4B cleanup (mlx-lm), idle auto-unload | `server/server.py`, `.venv/` |

## Keys
- **F19** French · **F18** English (changeable in Settings: F13–F20)
- Press again to stop & write · press the *other* key while listening to switch language · **Esc** cancels

## Install / rebuild
```
uv venv --python 3.13 .venv && uv pip install --python .venv/bin/python -r requirements.txt
# only for cloned voices / Voice Lab (also needs: brew install ffmpeg)
uv venv --python 3.13 .venv-tts && uv pip install --python .venv-tts/bin/python -r requirements-tts.txt
.venv/bin/python scripts/download_models.py     # one-time, ~4 GB
scripts/build_app.sh                            # builds, signs, installs to ~/Applications
open ~/Applications/SpeakAI.app
```
macOS ties permissions to the app's signature. Set your own bundle id / certificate in `scripts/build.local.sh` (ignored by git, see the
comments in `scripts/build_app.sh`); without a valid certificate the app is signed ad-hoc and permissions must be granted again after each rebuild.

First launch: grant **Accessibility** (hotkeys + typing) and **Microphone**.
Enable *Launch at login* from the menu-bar icon → Settings.

## Test the AI pipeline without touching the mic
```
.venv/bin/python server/server.py &            # then:
.venv/bin/python scripts/test_pipeline.py
```
`SpeakAI --demo` loops the island animation; `SpeakAI --snapshot dir` renders PNGs of every state.

## Files
- Config: `~/Library/Application Support/SpeakAI/config.json` · Logs: `~/Library/Logs/SpeakAI/server.log`

## Private data
Never committed (see `.gitignore`): `voices/` (recordings, transcripts, generated speech), `tts_samples/`, `scripts/build.local.sh`.
Outside the project: settings and logs, in the locations above. **The server log contains the text of your dictations and rewritten readings**: don't attach it to a public issue.

## Voice Lab (record clips → hear a Ming-3.0 cloned voice)
```
scripts/voicelab.sh            # opens http://127.0.0.1:47620 ; Ctrl-C quits and frees the memory
```
Record clips (8–15 s, quiet room), fix the transcript (it must match what you said word for word), tick clips and generate.
Clips are saved in `voices/clips/<id>/` (`audio.wav` + `meta.json`); generated audio in `voices/generated/`.
Run the standard 5-sentence test on chosen clips, scored and added to the listening page:
```
scripts/run_clone_test.sh c01,c03
```
TTS candidates and measurements: `tts_samples/index.html` (rebuild with `scripts/tts_page.py`). Bench venv: `.venv-tts`.

## Read aloud with your own voice (F17)
Select text anywhere → **F17** (configurable) → it is read aloud; same key or Esc stops, Space pauses. French/English is detected from the text.
- Voices: Settings → *Read aloud*. System voices, or **your cloned voices (★)** made in Voice Lab (Ming-3.0, zero-shot cloning).
  In Voice Lab each clip has *Use as my French / English voice*; Settings → *Open Voice Lab…* starts it.
- **Make it naturally vocal** (menu-bar menu, or Settings → *Read aloud*; off by default): a local LLM rewrites the text for the ear first.
  Lists become sentences, code and tables are summed up, links and symbols are said in plain words; plain prose is read as is, without the LLM.
  It reuses the dictation LLM, except when that is Spokenly Cleanup 1 (it can only clean transcripts): Qwen3-4B is then loaded (~2.5 GB, unloaded when idle).
  Instructions: `server/vocal_prompt.txt`, examples: `VOCAL_SHOTS` in `server/server.py`. The model can only write numbers that exist in the source text.
  Try it on a file (app running): `SpeakAI --natural-test file.txt`. If rewriting fails, the text is read as written.
- The cloned-voice engine (`.venv-tts`, ~1.7 GB) loads on demand (~11 s cold, ~5 s warm to first sound) and unloads after the idle delay
  chosen in Settings (default 5 min). If it fails, reading falls back to the system voice.
- Server endpoints: `POST /vocalize` (streams rewritten sentences), `POST /tts` (streams audio; `"natural": true` rewrites first), `/tts/warmup`, `/tts/render` (used by Voice Lab).

### Importing existing audio into Voice Lab
Drag audio/video files (wav, mp3, m4a, flac, mov…) onto the Lab page, or click the zone to choose them. Language is auto-detected (or force it);
long files are cut to a clean ~20 s stretch from "start at". Or put files in `voices/inbox/` (Settings → *Open drop folder*, or the button in the Lab):
they are imported automatically (`fr_…` / `en_…` in the name forces the language); originals move to `inbox/done/` (or `inbox/failed/`).
