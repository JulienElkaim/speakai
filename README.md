<p align="center"><img src="app/Resources/AppIcon-1024.png" width="128" alt="SpeakAI icon"></p>

# SpeakAI

**Talk instead of typing, and listen instead of reading.** SpeakAI is a Mac menu-bar app for voice dictation and read-aloud, in French and English. The AI models run on your Mac: your voice and your text stay on it.

## Features

- 🎙️ **Dictate anywhere.** Press a key, talk, press it again: the text is typed where your cursor is, or copied if no text field is active.
- ✨ **Clean text.** A local AI removes "um" and "euh", and keeps only your final version when you correct yourself ("Monday, no wait, Tuesday").
- 🔊 **Read aloud.** Select text in any app and press a key to hear it. French or English is detected automatically.
- 🗣️ **Make it naturally vocal.** Optional: rewrites text for the ear before reading. Lists become sentences; code and tables are summed up.
- 👤 **Your own voice.** Optional: record a short clip in Voice Lab and have texts read in your cloned voice.
- 💤 **Light when idle.** The AI models are unloaded from memory when you're not using them.

## Get started

> 🤖 **Ask your AI agent to do the setup!**
> For example: *"Set up https://github.com/JulienElkaim/speakai on my Mac by following the Get started section of its README. Tell me when I need to do something myself."*

**You need** a Mac with Apple Silicon (M1 or later), macOS 14 or later, and about 8 GB of free disk space. 16 GB of memory is recommended.

### 1. Install

Open **Terminal**, paste this line and press Return:

```bash
curl -fsSL https://raw.githubusercontent.com/JulienElkaim/speakai/main/install.sh | bash
```

It installs what's missing, downloads the AI models (about 2.6 GB), then builds and opens the app. If macOS asks to install the Command Line Tools, accept, wait for them to finish, and run the line again.

SpeakAI goes in the `SpeakAI` folder of your home folder. Keep that folder: the app needs it. **To update, run the same line again.**

### 2. Allow access

macOS asks for two permissions:

- **Accessibility**, for the shortcuts and for typing text. Turn SpeakAI on in System Settings › Privacy & Security › Accessibility.
- **Microphone**, the first time you dictate.

### 3. Try it

Click in any text field, press **F18**, say something in English, and press **F18** again. The first time takes a little longer, while the models load.

> **On a MacBook?** Its keyboard has no F17, F18 or F19. Click the SpeakAI icon in the menu bar › **Settings…**, then click a shortcut and press the keys you prefer, for example ⌃⌥E.

## Shortcuts

| Key | Action |
|---|---|
| **F18** | Dictate in English (press again to finish) |
| **F19** | Dictate in French (press again to finish) |
| **F17** | Read the selected text aloud (press again to stop) |
| **Space** | Pause or resume, while dictating or reading |
| **Esc** | Cancel or stop |

While dictating, press the other language's key to switch language. You can change the first three in Settings, where you can also turn on *Launch at login*.

## Optional extras

### Make it naturally vocal

Turn it on in the menu-bar menu, under *Read selection aloud*. Plain sentences are read as written; only lists, code, tables, links and symbols are rewritten. A small AI model does the rewriting, so the wording can occasionally be a bit loose.

### Use your own voice

Install the voice engine once:

```bash
brew install ffmpeg
curl -fsSL https://raw.githubusercontent.com/JulienElkaim/speakai/main/install.sh | bash -s -- --voice
```

Then:

1. Open **Voice Lab** from the menu-bar menu.
2. Record 8–15 seconds in a quiet room.
3. Check that the transcript matches what you said, word for word.
4. Click **Use as my French voice** or **Use as my English voice**.

The voice model (about 1.5 GB) downloads the first time you use it. Please only clone a voice with that person's permission.

You can also drop existing audio or video files onto the Voice Lab page. From long files, it keeps a clean stretch of about 12 seconds.

## Troubleshooting

| Problem | Solution |
|---|---|
| The keys do nothing | Check that SpeakAI is on in System Settings › Privacy & Security › Accessibility. |
| It's on, but the keys still do nothing | This can happen after an update. Remove SpeakAI from that list with **–**, add it again from the `Applications` folder in your home folder, and reopen the app. |
| "Python venv not found" | The `SpeakAI` folder was moved or deleted, or the install didn't finish. Run the install line again. |
| The first use is slow | The models are loading. Settings › *Memory* lets you keep them loaded longer. |
| Something else | Choose *Show server log* in the menu-bar menu. |

## Privacy

Audio and text are processed on your Mac. The internet is only used to install the app and download the AI models.

**The server log contains the text you dictate.** It stays on your Mac, in `~/Library/Logs/SpeakAI/`, but remove anything private before sharing it, for example in a GitHub issue.

Your recordings (`voices/`) are ignored by git, so they aren't committed by accident.

## For developers

<details>
<summary>Manual install, architecture, signing, tests and API</summary>

### Architecture

| Part | Role | Where |
|---|---|---|
| Menu-bar app (Swift) | Shortcuts, microphone, on-screen island, text insertion, settings | `app/` |
| Local server (Python, MLX) | Whisper large-v3-turbo for speech, Qwen3-4B for cleanup and natural reading | `server/server.py` |
| Voice Lab (Python + web page) | Recording and voice cloning with Ming-3.0 | `voicelab/` |

Settings are stored in `~/Library/Application Support/SpeakAI/config.json`.

### Install by hand

**1. Install the tools**

Install Apple's Command Line Tools, which include the compiler that builds the app. You don't need them if you already have Xcode.

```bash
xcode-select --install
```

Then install [uv](https://docs.astral.sh/uv/), which manages Python for you. With [Homebrew](https://brew.sh):

```bash
brew install uv
```

**2. Get SpeakAI**

Choose where the folder will live before you build: the app keeps using it, so if you move it later, build it again.

```bash
git clone https://github.com/JulienElkaim/speakai.git
cd speakai
uv venv --python 3.13 .venv
uv pip install --python .venv/bin/python -r requirements.txt
.venv/bin/python scripts/download_models.py
```

The last command downloads the AI models (about 2.6 GB, only once).

**3. Build and open the app**

```bash
scripts/build_app.sh
open ~/Applications/SpeakAI.app
```

A warning about signing is normal if you don't have an Apple developer certificate. The app still works.

### Keep permissions between rebuilds

macOS ties permissions to the app's signature, so use a stable one. Create `scripts/build.local.sh` (ignored by git):

```bash
SPEAKAI_BUNDLE_ID="com.yourname.speakai"
SPEAKAI_SIGN_ID="Apple Development"   # any identity from: security find-identity -v -p codesigning
```

### Test without the microphone

With the app running:

```bash
.venv/bin/python scripts/test_pipeline.py                                              # dictation, using macOS voices
~/Applications/SpeakAI.app/Contents/MacOS/SpeakAI --natural-test file.txt              # reads a file aloud in natural mode
~/Applications/SpeakAI.app/Contents/MacOS/SpeakAI --demo                               # loops the island animation (Ctrl-C to quit)
```

### Natural reading

- The instructions are in `server/vocal_prompt.txt` and the examples in `VOCAL_SHOTS` (`server/server.py`).
- It shares the dictation model, except with Spokenly Cleanup 1, which can only clean transcripts: Qwen3-4B is then loaded as well (about 2.5 GB).
- The model can only write digits that match a number in the source text, which prevents most wrong figures (numbers spelled out as words aren't checked).
- If the rewrite fails, the text is read with simple cleanup, or as written.

### Server API

On `127.0.0.1:47615`; every request needs the header `X-SpeakAI: 1`.

| Endpoint | Purpose |
|---|---|
| `GET /health` | Status and memory use |
| `POST /transcribe?lang=fr\|en` | Audio (float32, mono, 16 kHz) to text |
| `POST /refine` | Clean up a transcript |
| `POST /vocalize` | Rewrite text for the ear, streamed sentence by sentence |
| `POST /tts` | Cloned-voice audio, streamed (`"natural": true` rewrites first) |
| `POST /tts/render` | Cloned-voice audio to a file (used by Voice Lab) |
| `POST /warmup`, `/tts/warmup`, `/unload` | Load or free the models |

### Voice Lab files

- Clips are in `voices/clips/<id>/`, generated audio in `voices/generated/`.
- Files dropped into `voices/inbox/` are imported automatically; start the name with `fr_` or `en_` to force the language.
- `scripts/run_clone_test.sh c01,c03` runs a 5-sentence test on the chosen clips.

</details>

## License

SpeakAI's code is under the [MIT License](LICENSE). The AI models are downloaded separately and have their own licenses.
