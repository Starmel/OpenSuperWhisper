# OpenSuperWhisper

OpenSuperWhisper is a macOS application that provides real-time audio transcription with local speech recognition. It offers a seamless way to record and transcribe audio with customizable settings and keyboard shortcuts.

<p align="center">
<img src="docs/image.png" width="400" /> <img src="docs/image_indicator.png" width="400" />
</p>

## Features

- 🎙️ Real-time audio recording and transcription
- 🧠 Choose [Whisper](https://github.com/ggerganov/whisper.cpp), [Parakeet](https://github.com/AntinomyCollective/FluidAudio), or [tinyASR](https://github.com/dkaraush/tinyasr) and download models directly from the app
- ⌨️ Global keyboard shortcuts — key combination or single modifier key (e.g. Left ⌘, Right ⌥, Fn)
- 🖱️ Mouse button trigger — bind the middle or an extra (thumb) mouse button to start/stop recording
- ✊ Hold-to-record mode — hold the shortcut, modifier key or mouse button to record, release to stop
- 📁 Drag & drop audio files for transcription with queue processing
- 🎤 Microphone selection — switch between built-in, external, Bluetooth and iPhone (Apple Continuity) mics from the menu bar
- 🌍 Support for multiple languages with auto-detection
- 🇯🇵🇨🇳🇰🇷 Asian language autocorrect ([autocorrect](https://github.com/huacnlee/autocorrect))

## Installation

```shell
brew update # Optional
brew install opensuperwhisper
```

Or from [GitHub releases page](https://github.com/Starmel/OpenSuperWhisper/releases).

## Requirements

- macOS (Apple Silicon/ARM64)

## Using tinyASR

Choose **Settings → Model → tinyASR** or select tinyASR during first launch. Search **Languages** and choose **Download & Use**. If the language is already available, choose **Use**. The **Packs** tab lists the shared downloads and lets you remove them. For example, English, Russian and Ukrainian share a 33.4 MB pack. The first download adds about 6.5 MB for Silero VAD, TinyLID and TinyPar. The app verifies each archive before installation.

Choose a language in Settings or from the menu bar. **Auto-detect** selects one language per recording from all installed packs. Select a language explicitly to bypass detection or choose a writing system. The app remembers that choice for future automatic detection. Both recorded dictation and dropped files run locally. The file decoder keeps its last model loaded. Each live recording has its own streaming session.

| Dictation mode | While speaking | When you stop |
| --- | --- | --- |
| Live Typing (default) | The shortcut inserts confirmed phrases in the focused editor and shows tentative words in the indicator. | Only the remaining text is inserted. |
| Live Preview | Follow the draft in the indicator. | Paste the finished transcript once. |
| Standard | Record audio as usual. | Transcribe and paste after recording. |

Live Typing uses the standard macOS paste shortcut for confirmed phrases. It checks the original app and, where available, its window, focused field and caret. Keep the intended editor focused throughout dictation. In Herdr Desktop, stay in the same terminal pane because terminal cursor positions do not track text offsets. Esc leaves text already inserted in place. The previous clipboard is restored unless you copied something else or enabled Copy to Clipboard. The full result remains in history after a successful recording. Auto-paste settings apply to shortcut dictation. The main window previews speech without typing into other apps.

With Auto-detect, live recognition waits for an initial two-second audio sample and chooses a language once. For the quickest first preview, choose a language explicitly.

<img src="docs/tinyasr.png" width="420" alt="tinyASR language packs and automatic language selection">

## Support

If you encounter any issues or have questions, please:
1. Check the existing issues in the repository
2. Create a new issue with detailed information about your problem
3. Include system information and logs when reporting bugs

## Building locally

To build locally, you'll need:

    git clone git@github.com:Starmel/OpenSuperWhisper.git
    cd OpenSuperWhisper
    git submodule update --init --recursive
    brew install cmake libomp rust ruby
    gem install xcpretty
    ./run.sh build

In case of problems, consult `.github/workflows/build.yml` which is our CI workflow
where the app gets built automatically on GitHub's CI.

The build script fetches the pinned Rust source for tinyASR without the weights and builds the helper for Apple Silicon. To run its tests after building, use the commands below. The Xcode tests download a small test pack into `.build/tiny-test/models` on first use.

```sh
cargo test --locked --manifest-path TinyASR/Cargo.toml --target-dir build/tinyasr-target
TEST_RUNNER_OSW_TEST_TINYASR=1 xcodebuild test -scheme OpenSuperWhisper \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build \
  -clonedSourcePackagesDirPath SourcePackages -parallel-testing-enabled NO \
  -only-testing:OpenSuperWhisperTests/TinyASRTests CODE_SIGNING_ALLOWED=NO
```

## Contributing

Contributions are welcome! Please feel free to submit pull requests or create issues for bugs and feature requests.

### Contribution TODO list

- [x] Streaming transcription with tinyASR
- [ ] Custom dictionary / keyword boosting ([#19](https://github.com/Starmel/OpenSuperWhisper/issues/19))
- [ ] Intel macOS compatibility ([#15](https://github.com/Starmel/OpenSuperWhisper/issues/15))
- [ ] Agent mode ([#14](https://github.com/Starmel/OpenSuperWhisper/issues/14))
- [x] Background app ([#8](https://github.com/Starmel/OpenSuperWhisper/issues/8))
- [x] Support long-press single key audio recording ([#18](https://github.com/Starmel/OpenSuperWhisper/issues/18))

## License

The OpenSuperWhisper app source is licensed under the [MIT License](LICENSE). The separate [tinyASR helper](TinyASR), its [upstream library and model packs](https://github.com/dkaraush/tinyasr/tree/39021c5372df3d311c9968583c60331e03ab097b#license) use GPL-3.0-or-later. The helper runs as a child process. The app bundles its complete buildable source and GPL text in `Contents/Resources/tinyasr-source.tar.gz`. Extract the archive and run `./Scripts/build-tinyasr.sh` with Rust installed to rebuild it offline. Model packs are downloaded separately from upstream. See the upstream notices for Silero VAD and training data attribution.

## Whisper Models

You can download Whisper model files (`.bin`) from the [Whisper.cpp Hugging Face repository](https://huggingface.co/ggerganov/whisper.cpp/tree/main). Place the downloaded `.bin` files in the app's models directory. On first launch, the app will attempt to copy a default model automatically, but you can add more models manually.

### Hebrew (ivrit.ai)

For Hebrew transcription, download the **"Turbo V3 Hebrew"** model from Settings → Model. It is [ivrit.ai](https://www.ivrit.ai/)'s Hebrew fine-tune of `whisper-large-v3-turbo` ([whisper-large-v3-turbo-ggml](https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml)) — the same base model as the other "Turbo V3" entries, but tuned for Hebrew. Selecting it automatically sets the input language to Hebrew, which these models require to be set explicitly.

### Orukeet preview

Settings → Model → Parakeet includes an optional **Orukeet (preview)** choice for
local transcription in 25 languages. The app downloads the portable Core ML
bundle from a pinned [Hugging Face release](https://huggingface.co/oruk/orukeet),
checks the manifest, size and SHA-256, then compiles it on your Mac. Subsequent
use reads its separate local cache without model-download requests. Existing
model defaults are unchanged.

The weights are CC BY-SA 4.0 and retain Oruk and NVIDIA Parakeet attribution.
This preview uses the baseline Core ML export; no speed or accuracy advantage
over the current Parakeet choice is claimed for this app.
