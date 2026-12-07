# Long-form transcription fixtures

`long_en.m4a` and `long_ru.m4a` are fixed speech snapshots generated once from
the adjacent UTF-8 transcripts with macOS system voices:

```sh
say -v Samantha -r 165 -f long_en.txt -o long_en.aiff
say -v Milena -r 165 -f long_ru.txt -o long_ru.aiff
ffmpeg -i INPUT.aiff -ar 16000 -ac 1 -c:a aac -b:a 48k OUTPUT.m4a
```

They contain checkpoint phrases near the beginning, middle, and end so an
integration test can distinguish formatting regressions from lost or clipped
audio. Some phrases cross the decoder windows near 30, 60, and 90 seconds; the
test inspects the raw segments and verifies ordered, non-duplicated joins. The
fixtures are synthetic and contain no third-party recordings. Keep
the committed M4A files in CI: `say` output can change between macOS and voice
versions, so regenerating them is not byte-for-byte reproducible.

SHA-256:

- `long_en.m4a`: `34c051c05fd076777903aae3694aef7386e9ad92126996cc3839655df1adf691`
- `long_ru.m4a`: `6af9e64b6fc78ee90860da0576632644bb804a5cbedb876c026f54f0e9448326`

The language integration test is opt-in when no multilingual model is present.
Point it at any real multilingual whisper.cpp model:

```sh
OSW_TEST_MULTILINGUAL_MODEL=/path/to/ggml-tiny.bin \
  xcodebuild test -project OpenSuperWhisper.xcodeproj \
  -scheme OpenSuperWhisper -destination 'platform=macOS' \
  -only-testing:OpenSuperWhisperTests/WhisperLongFormLanguageIntegrationTests
```

For a local smoke test, the official multilingual tiny model can be cached in
the path that the test discovers automatically:

```sh
mkdir -p .build/test-models
curl -L --fail \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.bin \
  -o .build/test-models/ggml-tiny.bin
```

## Whisper engine comparison, 2026-11-17

With large-v3-turbo already loaded, the Swift `WhisperEngine` took about 2.8 s
for the English fixture and 3.2 s for the Russian fixture on an Apple M1 Max.
Word error counts were identical before and after the update.

| App engine and Silero VAD | English (97.2 s) | English word errors | Russian (106.6 s) | Russian word errors |
| --- | ---: | ---: | ---: | ---: |
| whisper.cpp 1.9.3, Silero 5.1.2 | 2.746 s | 1/292 (0.34%) | 3.176 s | 10/228 (4.39%) |
| whisper.cpp 1.9.5, Silero 6.2.0 | 2.767 s | 1/292 (0.34%) | 3.226 s | 10/228 (4.39%) |

A standalone Swift driver compiled the production engine and bindings with
optimization, loaded the model once, and warmed it on `jfk.wav`. Each timing
covers `transcribeAudio(url:settings:)` on the original M4A file, including
conversion and VAD. The table shows the median of three runs. Settings used
the fixture language, greedy decoding, zero initial temperature, an empty
prompt, and a VAD threshold of 0.5.

On the updated engine, beam search with a beam size of 5 took 3.107 s for
English and 4.281 s for Russian with the same error counts as greedy decoding.
The app retains greedy decoding as its default.

### Command-line engine comparison

In a separate process-level benchmark, the updated engine and VAD reduced the
median Russian time by 7.7%. The English fixture took 2.2% longer.

| whisper.cpp | Silero VAD | English (97.2 s) | English word errors | Russian (106.6 s) | Russian word errors |
| --- | --- | ---: | ---: | ---: | ---: |
| 1.9.3 | 5.1.2 | 3.402 s | 1/292 (0.34%) | 4.259 s | 10/228 (4.39%) |
| 1.9.5 | 5.1.2 | 3.504 s | 1/292 (0.34%) | 4.401 s | 10/228 (4.39%) |
| 1.9.5 | 6.2.0 | 3.476 s | 1/292 (0.34%) | 3.930 s | 10/228 (4.39%) |

The measurements cover a fresh `whisper-cli` process, including model loading,
voice activity detection (VAD), and decoding. The desktop app keeps the model
loaded between recordings. Both binaries used the project's `libwhisper` CMake
configuration in Release mode on macOS 26.4.1 with Metal and Flash Attention.
The runs used the same `ggml-large-v3-turbo.bin` (SHA-256
`1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69`).

To repeat the measurement, build the `whisper-cli` target from each checkout
and supply its path as `CLI`, the Whisper model as `MODEL`, and the Silero model
as `VAD`. Run the following from the project root with `lang` set to `en` or `ru`.

```sh
out=$(mktemp -d)
ffmpeg -loglevel error -i "OpenSuperWhisperTests/Fixtures/long_${lang}.m4a" \
  -ac 1 -ar 16000 "$out/input.wav"
time "$CLI" -m "$MODEL" -l "$lang" -t 8 -bs 1 -bo 5 -fa \
  --vad --vad-model "$VAD" -otxt -of "$out/transcript" -f "$out/input.wav"
```

Warm each configuration once on `jfk.wav`, then take the median of three
runs per language, rotating the order of configurations each round. Compare
`transcript.txt` with the corresponding fixture transcript. The word error rate
is the number of word insertions, deletions, and substitutions divided by the
reference word count, after lowercasing and splitting on non-alphanumeric
characters. These two synthetic recordings cover clean speech in explicit
language mode.
