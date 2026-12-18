# CallRecorder

**A lightweight menu-bar app for macOS that records your calls, transcribes them on your Mac, and keeps a searchable library of every meeting.**

English · [Русский](README.ru.md)

![License: MIT](https://img.shields.io/badge/license-MIT-blue)
![macOS 14.2+](https://img.shields.io/badge/macOS-14.2%2B-lightgrey)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-required-lightgrey)

![CallRecorder library](docs/images/library.png)

CallRecorder sits in the menu bar and records calls from any app: Zoom, Google Meet in the browser, Telegram, Teams, Yandex Telemost and others. It records two separate tracks, your microphone and the other participants, without virtual audio drivers. After the call it can transcribe the recording, tell the speakers apart and write a summary with tasks and decisions. Transcription and speaker separation run locally on your Mac.

> The app's interface is currently in Russian only. More languages are planned.

## Features

- **Automatic or manual recording.** Turn on auto-recording and CallRecorder starts when a chosen app takes the microphone and stops when the call ends. Zoom and Yandex Telemost are on the list by default, and you can add any app. Any call can also be recorded by hand with **⌃⌥⌘R**.
- **Two clean tracks.** Your voice (`mic.m4a`) and system audio with the other participants (`system.m4a`) are saved separately, using Core Audio taps. A small recording pill at the edge of the screen shows the timer and a stop button.
- **On-device transcription.** Whisper models (large-v3-turbo or large-v3, via [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift)) and speaker diarization ([FluidAudio](https://github.com/FluidInference/FluidAudio), community-1) run on your Mac. Models are downloaded only when you click **Download**.
- **Meeting library.** Search across titles, summaries and transcripts, play both tracks together, follow the speaker timeline and jump to any line of the transcript. Export to Markdown.
- **People and voices.** Name a speaker once and CallRecorder recognises their voice in later meetings. The voice bank stays on your Mac.
- **AI summaries, if you want them.** Get a summary, tasks and decisions from the transcript through Claude Code or Codex (your subscription), a local model in Ollama, or the Anthropic or OpenAI API with your own key. Nothing is sent unless you click **Analyze** or turn on automatic analysis.
- **Import audio files.** Drop in a voice memo, mp3, wav or a video, and it is transcribed like a recorded call.
- **Optional screen recording.** Save a 5 fps video of the main screen next to the audio. It stays on your Mac.
- **Optional S3 backup.** Upload recordings to any S3-compatible storage with a write-only key.
- **API and MCP.** A local HTTP API (off by default, `127.0.0.1` only, token required) and an MCP server, `callrec-mcp`, let Claude Code, Claude Desktop and other clients search your meetings and read summaries and transcripts.
- **Light and fast.** The menu-bar process uses AppKit only and is built to stay under 0.5 % CPU and 30 MB of memory while idle.
- **Signed self-updates.** Updates are checked once a day, verified with an Ed25519 signature and rolled back if the new version fails to start.

## Screenshots

| Meeting with transcript | People |
|---|---|
| ![Transcript](docs/images/transcript.png) | ![People](docs/images/people.png) |

| Settings | Transcription models |
|---|---|
| ![Settings](docs/images/settings.png) | ![Models](docs/images/models.png) |

| Menu during a call | Recording pill |
|---|---|
| ![Menu](docs/images/menu.png) | ![Recording pill](docs/images/pill.png) |

## Privacy

Recordings, transcripts, people and voices are stored on your Mac in `~/Library/Application Support/CallRecorder`. There is no telemetry. CallRecorder goes online only for:

- downloading or checking transcription models on Hugging Face, when you click;
- checking for updates once a day (can be turned off in Settings);
- uploading to your S3 storage, if you set it up;
- sending a transcript to the analysis service you chose, when you click **Analyze** or turn on automatic analysis. Audio is never sent.

Recording laws differ between countries. Tell the other participants that you are recording. While recording, a red dot shows in the menu bar and the recording pill is on screen.

## Requirements

- Mac with Apple Silicon (M1 or later)
- macOS 14.2 or later
- About 1 GB of free space for the main transcription model

## Install

1. Download the latest `.zip` from [Releases](https://github.com/crazyursus92/call-recorder/releases/latest).
2. Unzip it and move **CallRecorder.app** to **Applications**.
3. Open it. The app is not notarized yet, so macOS may block the first launch. Open **System Settings → Privacy & Security** and click **Open Anyway**.

### First launch

A setup window asks for permissions. You can open it again later in **Settings → Permissions**.

1. **Microphone**: required.
2. **System audio recording**: required to record the other participants. It is under **Privacy & Security → Screen & System Audio Recording → System Audio Recording Only**.
3. **Accessibility**: optional. It lets CallRecorder use the call window's title as the meeting name.
4. **Screen Recording**: only if you turn on screen recording.

### Keyboard shortcuts

| Shortcut | Action |
|---|---|
| ⌃⌥⌘R | Start or stop recording |
| ⌃⌥⌘M | Open the library |
| ⌃⌥⌘H | Hide or show the recording pill |

On a MacBook with a notch the menu-bar icon can end up hidden. The library has the same controls, and ⌃⌥⌘M always opens it.

## Use with Claude and other MCP clients

1. In CallRecorder, turn on **Settings → General → API for apps (this Mac only)**.
2. Add the MCP server, for example in Claude Code:

   ```bash
   claude mcp add callrecorder -- /Applications/CallRecorder.app/Contents/MacOS/callrec-mcp
   ```

3. Ask things like "What did we decide with the supplier this month?". See [docs/MCP.md](docs/MCP.md) for the tools and setup in other clients.

## Build from source

You need Xcode Command Line Tools (Swift 5.9 or later). SwiftPM downloads WhisperKit and FluidAudio during the build.

```bash
git clone https://github.com/crazyursus92/call-recorder.git
cd call-recorder
scripts/build-app.sh          # builds build/CallRecorder.app
open build/CallRecorder.app
```

The build signs the app with the first Apple Development certificate it finds, or ad hoc if there is none. Keep using the same certificate: when the signature changes, macOS resets the permissions you granted. Set `SIGN_IDENTITY` to choose another certificate.

Run the tests with a separate data folder so they don't touch your real recordings:

```bash
CALLRECORDER_HOME=$(mktemp -d) swift test
```

## Documentation

The detailed docs are in Russian for now.

- [Full user guide](docs/GUIDE.ru.md): auto-recording rules, S3 setup, library, models, updates, file layout
- [MCP server](docs/MCP.md) and [API contract](docs/MCP-API.md)
- [Transcription models](docs/MODELS.md)
- [Analyze button](docs/ANALYZE.md)
- [Importing audio files](docs/IMPORT.md)
- [Status for widgets](docs/STATUS-API.md)
- [Updates](docs/UPDATES.md)
- [Product spec](SPEC.md) and [module contract](CONTRACT.md)

## Limitations

- Without headphones, the other participants' voices also reach your microphone as an echo.
- System audio includes every app except CallRecorder, so notifications and music end up in the recording.
- Apple Silicon only. Intel Macs are not supported.

## Contributing

Bug reports and pull requests are welcome. Please open an issue first for larger changes.

## License

CallRecorder is released under the [MIT License](LICENSE). Third-party libraries and models keep their own licenses, listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
