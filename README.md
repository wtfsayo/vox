# Vox

Record a meeting or transcribe a file on macOS or Linux. Vox runs locally and downloads only the models you use. It has routes for 127 languages and regional varieties, including the [70 most spoken languages by total speakers](https://www.ethnologue.com/insights/ethnologue200/). No API key or audio upload.

## Install

On **macOS 15 or newer**, use [Homebrew](https://brew.sh/) on Apple Silicon or Intel:

```sh
brew install wtfsayo/tap/vox
vox doctor
vox                               # record a meeting, then press Enter
vox interview.m4a -l es           # writes interview.txt
```

Homebrew installs FFmpeg, Python 3.12 and an isolated environment. To update, run `brew update` then `brew upgrade wtfsayo/tap/vox`.

On **Linux AMD64 or ARM64** (glibc 2.34 or newer), download the `linux-amd64` or `linux-arm64` archive and `SHA256SUMS` from the [release page](https://github.com/wtfsayo/vox/releases/latest). Run these commands in the download directory on Ubuntu 24.04:

```sh
sudo apt install python3.12-venv ffmpeg pulseaudio-utils
archive="vox-0.5.0-linux-$(dpkg --print-architecture).tar.gz"
grep "  $archive\$" SHA256SUMS | sha256sum -c -
tar -xzf "$archive"
cd "${archive%.tar.gz}"
python3.12 -m venv ~/.local/share/vox/venv
source ~/.local/share/vox/venv/bin/activate
python -m pip install --only-binary=:all: --require-hashes -r requirements.txt
python -m pip install --no-deps ./*.whl
vox doctor
vox interview.m4a --mode fast
```

Activate the environment again in new shells, or add `~/.local/share/vox/venv/bin` to `PATH`. The archives include TinyASR for the selected CPU. No Rust compiler or GPU is required on Linux or Intel Macs.

## Record a meeting

In an interactive terminal, `vox` starts `vox record`. Get consent first. Vox records the default microphone and system audio together. System audio includes other apps and notifications. Use headphones to keep speaker audio out of the microphone.

```sh
vox record --source mic -l ja --mode fast
vox record --source system -l auto
vox record --source both -l fr --mode quality --duration 60 --json
```

**Linux:** Recording needs a running PulseAudio or PipeWire-Pulse session, `pactl` and `parec`. Choose the default microphone and playback device before recording. Vox reads the default output's monitor without changing your audio settings. Run `pactl info` to inspect the defaults. File transcription works without an audio server.

**macOS:** Select your microphone in **System Settings > Sound > Input** before starting. `--source mic` needs only microphone access. `--source system` uses an [audio-only Core Audio tap](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps) for sound playing on the Mac. It doesn't need microphone or screen access. The default needs both audio permissions.

If macOS asks, allow **Microphone** and **System Audio Recording Only** for the app running Vox. Leave screen capture off. Apple [groups the audio-only control with screen recording](https://support.apple.com/guide/mac-help/control-access-screen-system-audio-recording-mchld6aa7d23/mac) in Privacy & Security. Run `vox doctor` to check the microphone. macOS checks playback access when the tap starts.

Wait for the recording message, then press Enter to stop. Vox saves `meeting.wav` and transcribes it to `meeting.txt` in a private session folder under `~/.local/share/vox/recordings/`. A new session never overwrites an earlier one. The audio stays there until you delete it, even if transcription fails. `-o` changes the transcript destination, not the audio location. JSON returns the recording path and transcript instead of creating a text file.

Bare `vox` won't record from a pipe. Use `vox -` to transcribe piped media. For scripts or JSON, use `vox record --duration SECONDS` (up to 86400). `--dry-run` checks the plan without opening devices. Model downloads start after recording stops. To work offline, fetch your chosen route beforehand.

## Choose a language and mode

```sh
vox interview.m4a --dry-run       # inspect the download without fetching it
vox talk.mp4 -l Spanish --mode fast
vox lecture.wav -l fr --mode quality
vox note.mp3 -l auto -o -         # detect language and print the transcript
vox languages --ranked            # ranks 1–70, names, codes and engines
vox languages --ranked --mode fast --json
vox languages                     # full catalog
```

Use `-l` with a language name, short code or ISO 639-3 code. The default is English. `-l auto` uses Whisper for detection regardless of mode. With no mode, Vox uses the usual route for the language.

- `--mode fast` prefers a small TinyASR pack. For English, that's about 36 MB.
- `--mode quality` prefers [Parakeet Ultra](https://huggingface.co/ramakairi/parakeet-ultra-mlx) on Apple Silicon and Parakeet v3 on CPU for 25 languages. Both detect speech automatically and can't force the requested language. The mode doesn't guarantee a more accurate transcript.
- When the preferred model doesn't cover a language, Vox keeps its usual route. For example, Japanese uses TinyASR and Swahili uses Omnilingual in either mode. Check `engine` and `note` in JSON. To require a particular engine, use `-m` instead of `--mode`.

First-use downloads depend on the platform. Linux and Intel Macs run quantized Parakeet and Whisper models through sherpa-onnx. Apple Silicon uses MLX. The two backends cache separate weights.

| Language or override | Apple Silicon | Linux and Intel Macs |
| --- | --- | --- |
| English | [Cohere Transcribe 2 Nano](https://huggingface.co/mlx-community/cohere-transcribe-2.0-nano-bf16), 943 MB | Parakeet v3 int8, 672 MB |
| `-m nano` | 14 languages or auto | Unavailable |
| `-m ultra` | Parakeet Ultra, 2.51 GB | Unavailable |
| `-m parakeet` | Parakeet v3, 2.51 GB | Parakeet v3 int8, 672 MB |
| English with `--mode fast` | TinyASR, 36 MB | TinyASR, 36 MB |
| `-l auto` | Whisper large-v3 Turbo, 1.61 GB | Whisper base, 161 MB |
| `-m omni` | Omnilingual ASR, 328 MB | Omnilingual ASR, 328 MB |
| `-m whisper-cpu` | whisper.cpp tiny.en, 78 MB | whisper.cpp tiny.en, 78 MB |
| `-m whisper-tiny` | Whisper tiny.en, 74 MB | Unavailable |
| `-m qwen` | Qwen3-ASR 0.6B, 713 MB | Unavailable |

Only `-m whisper-cpu` needs a separate `whisper-cli` executable from whisper.cpp. Some regional varieties use broader language labels. For example, CPU routes for Wu Chinese use Whisper's Chinese label instead of Qwen's.

`vox languages` shows platform preferences. `vox fetch -l en --dry-run --json` checks the current machine. Vox checks the runtime, tests Metal for MLX, and compares missing downloads with free cache space. Under macOS memory pressure or below 1 GiB of available Linux memory (including visible cgroup v2 limits), only TinyASR is considered. These checks can't guarantee that a model or a long recording will fit. If no compatible model remains, Vox fails before capture. Automatic detection never falls back to a single-language pack.

`selection.skipped` explains why a preference was unavailable. Reuse `selection.replay` as arguments to `vox fetch`, `vox record` or `vox transcribe` to pin that language and model across commands. Add `--offline` to forbid downloads. A pin fails rather than silently changing models. Without a pin, offline mode can choose another compatible cached route. Vox doesn't change engines during a job.

The ranking follows Ethnologue's 2026 list and counts first- and second-language speakers. An earlier Apple Silicon evaluation covered one speech sample per ranked language, with reference transcripts for 48. It did not test every model choice. Hakka recognition was poor on the sample. Check names, numbers and language switches against the audio.

## Prepare for offline use

```sh
vox fetch -l pt --mode fast --dry-run --json
vox fetch -l pt --mode fast
vox meeting.wav -l pt --mode fast --offline
vox models --json
```

Vox fetches pinned files from Hugging Face, not the whole collection. Languages in one TinyASR pack share the download. Shared files like the voice activity detector download once. If a transfer stops, rerun the same command. Vox requests the remaining bytes, restarts if the server can't resume, and verifies the complete file before using it. `downloadBytes` counts whole missing files, including any partial transfers.

Models live under `~/.local/share/vox/models`. Set `VOX_HOME` to change the cache root. `--offline` refuses missing files and tells you what to fetch. It doesn't block a separate tool you use to obtain the recording. Vox accepts local files or stdin, not URLs.

For YouTube, download the original audio first, without subtitles. For example, with [yt-dlp](https://github.com/yt-dlp/yt-dlp) installed:

```sh
yt-dlp --ignore-config --no-playlist --no-write-subs --no-write-auto-subs \
  -f 'bestaudio[language^=ja][language!*=dubbed]' -x --audio-format wav -o 'talk.%(ext)s' "$URL"
vox talk.wav -l ja
```

If the source doesn't label its audio, inspect `yt-dlp -F "$URL"` and select the original track by ID.

## Scripts and agents

```sh
vox help --all --json
vox interview.m4a --json --fields language,engine,transcript
vox - -l sw --offline --json < meeting.wav
vox transcribe interview.m4a --json -o edited.txt
```

- A file input normally creates a new `.txt` and prints the path. Vox refuses to overwrite an existing file. `-o -` prints the text. Piped input uses a temporary file and prints the text by default.
- `--json` writes one result to stdout and creates no transcript file unless you pass `-o PATH`. A failure leaves stdout empty and writes one error to stderr with `reason`, `message`, `next` and `data`. Use `next[].argv` without invoking a shell. Human progress goes to stderr and is suppressed in JSON mode.
- `vox doctor --json` checks the runtime, native library, decoder, storage and (on Apple Silicon) Metal without fetching a model. Required failures return the checks in `data.checks` on stderr. A missing optional `whisper-cli` doesn't fail the installation.
- Exit codes: `0` success, `1` operation or required check failed, `2` invalid input, `130` interrupted, `143` terminated.

## Reproduce a benchmark

Download the [release archive](https://github.com/wtfsayo/vox/releases/latest), unpack it, and run these commands from its directory. The default example synthesizes one English sentence with the macOS Samantha voice or FFmpeg's `flite` filter on Linux. If FFmpeg lacks that filter, pass a recording instead.

```sh
vox fetch -m tinyasr
vox fetch -m parakeet
python3.12 benchmarks/bench.py -m tinyasr -m parakeet -n 3

# For an accuracy comparison, use a short clip and a human-checked reference.
python3.12 benchmarks/bench.py clip.wav -l en -m parakeet -n 3 -r reference.txt
sqlite3 -header -column benchmarks.sqlite3 \
  'SELECT session_id, engine, successful_runs, failed_runs, median_seconds, mean_cer FROM summaries;'
```

Each run starts a new `vox --offline` process. Timing includes startup, model loading and decoding, not downloads. Speed is audio duration divided by elapsed time: 10× means one minute of audio took six seconds. Character error rate is edit distance divided by reference length after Unicode normalization, case folding, punctuation removal and whitespace cleanup. Lower is better. A synthetic sentence checks the installation, not real-world accuracy.

The SQLite database stores audio and reference hashes, runtime and hardware details, individual timings and summaries, not recordings or transcripts. Compare results on matching inputs. The synthesized voice can vary by macOS release.

## Build from source

From the repository root or unpacked source directory, with FFmpeg and Python 3.12 installed:

```sh
python3.12 -m venv .venv
.venv/bin/python -m pip install --upgrade pip==26.3.1
lock=requirements-cpu.txt
if [ "$(uname -sm)" = "Darwin arm64" ]; then lock=requirements.txt; fi
.venv/bin/python -m pip install --only-binary=:all: --require-hashes -r "$lock"
.venv/bin/python -m pip install --no-deps .
.venv/bin/vox doctor
.venv/bin/python -m unittest discover -s tests
```

The source archive includes all four native targets. Each wheel packages only its own binaries. To rebuild the macOS recorder with Xcode Command Line Tools, run `python3.12 -m tools.build_capture`. To rebuild TinyASR for the current platform, run `python3.12 -m tools.build_native` with a Rust compiler supporting the 2024 edition. The build fetches pinned upstream sources and checks their Git blob IDs.

## License

Vox is [MIT licensed](LICENSE). The bundled TinyASR library uses Apache 2.0. Model weights are downloaded separately and retain their upstream terms. See [NOTICE](NOTICE).
