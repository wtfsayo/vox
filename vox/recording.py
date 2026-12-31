"""Record native audio streams, then publish a single local transcription input."""

import json
import os
import select
import subprocess
import sys
import tempfile
from datetime import datetime
from pathlib import Path

from .cache import home
from .runtime import LIB, LINUX

HELPER = LIB / "vox-capture"
SOURCES = ("both", "mic", "system")


def permissions():
    if LINUX:
        from . import linux_audio

        return linux_audio.permissions()
    try:
        status = subprocess.run(
            [HELPER, "--check"], capture_output=True, check=True, timeout=5
        )
        return json.loads(status.stdout)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def _announce(source):
    label = {
        "both": "microphone + system audio",
        "mic": "microphone",
        "system": "system audio",
    }[source]
    print(f"Recording {label}. Press Enter to stop.", file=sys.stderr, flush=True)


def _capture(directory, source, duration, interactive):
    with (
        tempfile.TemporaryFile(mode="w+") as errors,
        subprocess.Popen(
            [HELPER, source],
            cwd=directory,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=errors,
            start_new_session=True,
        ) as child,
    ):
        try:
            if not select.select([child.stdout], [], [], 60)[0]:
                raise RuntimeError(
                    "Recorder did not start. Check macOS audio permissions and try again."
                )
            ready = child.stdout.readline() == b"READY\n"
            if ready:
                if interactive:
                    _announce(source)
                readers = [child.stdout]
                if interactive:
                    readers.append(sys.stdin)
                readable, _, _ = select.select(readers, [], [], duration)
                if sys.stdin in readable:
                    sys.stdin.readline()
        finally:
            # Closing the control pipe also stops capture if the parent is interrupted.
            child.stdin.close()
            try:
                child.wait(timeout=10)
            except subprocess.TimeoutExpired as exc:
                child.kill()
                raise RuntimeError("Recorder did not finish saving audio.") from exc
        if child.returncode or not ready:
            errors.seek(0)
            raise RuntimeError(
                errors.read().strip() or "Audio capture stopped unexpectedly."
            )


def _mix(directory, source, offsets=None, warning=None):
    command = ["ffmpeg", "-nostdin", "-v", "error", "-n"]
    inputs = ("mic", "system") if source == "both" else (source,)
    raw = offsets is not None
    extension = "s16le" if raw else "caf"
    for name in inputs:
        if raw:
            command.extend(["-f", "s16le", "-ar", "16000", "-ac", "1"])
        command.extend(["-i", f"{name}.{extension}"])
    if source == "both":
        if not raw:
            offsets = json.loads((directory / "offsets.json").read_text())
            if offsets.get("systemSilent"):
                warning = "No system audio received. Check audio-only access if you expected playback."
        filters = []
        for i, name in enumerate(inputs):
            samples = round(offsets[name] * 16000)
            filters.append(
                f"[{i}:a]aformat=sample_rates=16000:channel_layouts=mono,"
                f"adelay={samples}S[{name}]"
            )
        filters.append(
            "[mic][system]amix=inputs=2:duration=longest:dropout_transition=0"
        )
        command.extend(["-filter_complex", ";".join(filters)])
    command.extend(
        ["-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-rf64", "auto", "mix.wav"]
    )
    result = subprocess.run(
        command, cwd=directory, capture_output=True, text=True, check=False
    )
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or "Could not mix recorded audio.")
    recording = directory / "meeting.wav"
    os.replace(directory / "mix.wav", recording)
    for name in inputs:
        (directory / f"{name}.{extension}").unlink()
    (directory / "offsets.json").unlink(missing_ok=True)
    return recording, warning


def record(source, duration, interactive):
    root = home() / "recordings"
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    directory = Path(
        tempfile.mkdtemp(prefix=datetime.now().strftime("%Y%m%d-%H%M%S-"), dir=root)
    )
    try:
        if LINUX:
            from . import linux_audio

            offsets, warning = linux_audio.capture(
                directory, source, duration, _announce if interactive else None
            )
            return _mix(directory, source, offsets, warning)
        _capture(directory, source, duration, interactive)
        return _mix(directory, source)
    except (RuntimeError, OSError, ValueError) as exc:
        if any(directory.iterdir()):
            raise RuntimeError(f"{exc} Check partial audio in {directory}") from exc
        directory.rmdir()
        raise
