# Vox

Vox turns speech into text on your own computer. Record a call, dictate a note, or transcribe an audio or video file. There's a native Mac app and a command-line tool for macOS and Linux.

**Your audio stays on your machine.** You don't need an account, API key, or subscription. Vox downloads a speech model the first time you need it. Once it's on disk, you can transcribe offline.

## Why Vox?

You shouldn't have to compare speech models before you can transcribe an interview. Tell Vox the language and it chooses a model based on your hardware, available memory, and disk space. If you already know which model you want, you can pick it yourself.

Vox supports 127 languages and regional varieties. It runs on Apple Silicon, Intel Macs, and Linux CPUs (AMD64 and ARM64). The Mac app and CLI share downloaded models, so you can switch between them without downloading the same model twice.

## Get started

On macOS 15 or later, install the CLI with [Homebrew](https://brew.sh/):

```sh
brew install wtfsayo/tap/vox
vox interview.m4a
```

That writes `interview.txt` next to the recording. English is the default. For another language, use its name or code, for example `vox interview.m4a -l es` for Spanish. Use `-l auto` if you're unsure.

To record a meeting, get everyone's consent first. Run `vox` in a terminal and press Enter to stop. By default, Vox captures your microphone and everything playing through your computer, including notifications. On macOS it needs audio permissions, not screen access.

### Mac app

Homebrew installs the CLI only. To build the app, install the CLI first, then run these commands from the repository root with Xcode 26 or later:

```sh
./macos/build.sh
open macos/.build/Vox.app
```

The app lets you dictate from the menu bar and search saved transcripts while listening back to the recording. Dictation history is off by default. The standard build stores your library locally. Builds signed for iCloud can optionally sync saved transcripts, never audio.

### Linux

Download the `linux-amd64` or `linux-arm64` archive and `SHA256SUMS` from the [latest release](https://github.com/wtfsayo/vox/releases/latest). Linux needs glibc 2.34 or later. Live recording needs PulseAudio or PipeWire-Pulse.

<details>
<summary>Install on Ubuntu 24.04</summary>

Run these commands in the download directory. Set the version to match your archive.

```sh
sudo apt install python3.12-venv ffmpeg pulseaudio-utils
version=0.5.0
archive="vox-$version-linux-$(dpkg --print-architecture).tar.gz"
grep -F "  $archive" SHA256SUMS | sha256sum -c - &&
  tar -xzf "$archive" &&
  cd "${archive%.tar.gz}" &&
  python3.12 -m venv ~/.local/share/vox/venv &&
  source ~/.local/share/vox/venv/bin/activate &&
  python -m pip install --only-binary=:all: --require-hashes -r requirements.txt &&
  python -m pip install --no-deps ./*.whl &&
  vox doctor
```

Run `source ~/.local/share/vox/venv/bin/activate` in each new shell.

</details>

## Using Vox in scripts

`vox interview.m4a --json` prints a structured result instead of writing a text file. Use `vox help --all` for the full command reference or `vox languages` to see which models cover your language.

## License

Vox is [MIT licensed](LICENSE). The bundled TinyASR library uses Apache 2.0. Model weights have their own licenses. See [NOTICE](NOTICE).
