"""Capture the current PulseAudio or PipeWire-Pulse session without rerouting it."""

import os
import select
import shutil
import subprocess
import sys
import tempfile
from contextlib import ExitStack, contextmanager
from time import monotonic


def _pactl(*args):
    try:
        result = subprocess.run(
            ["pactl", *args],
            check=False,
            env={**os.environ, "LC_ALL": "C"},
            capture_output=True,
            text=True,
            errors="replace",
            timeout=5,
        )
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError("PulseAudio or PipeWire-Pulse did not respond.") from exc
    if result.returncode:
        raise RuntimeError(
            "Cannot query PulseAudio or PipeWire-Pulse. " + result.stderr.strip()
        )
    return result.stdout


def _devices():
    defaults = {}
    for line in _pactl("info").splitlines():
        key, _, value = line.partition(":")
        defaults[key] = value.strip()

    devices = {}
    name = None
    for line in _pactl("list", "sources").splitlines():
        key, _, value = line.strip().partition(":")
        if key == "Name":
            name = value.strip()
        elif key == "Monitor of Sink" and name:
            sink = value.strip()
            if sink == "n/a":
                if name == defaults.get("Default Source"):
                    devices["mic"] = name
            elif sink and sink == defaults.get("Default Sink"):
                devices["system"] = name
            name = None
    return devices


def _missing():
    return [name for name in ("pactl", "parec", "ffmpeg") if not shutil.which(name)]


def permissions():
    if _missing():
        return None
    try:
        devices = _devices()
    except (OSError, RuntimeError):
        devices = {}
    return {"input": "mic" in devices, "system": "system" in devices}


@contextmanager
def _stream(device):
    with (
        tempfile.TemporaryFile() as errors,
        subprocess.Popen(
            [
                "parec",
                "--raw",
                "--format=s16le",
                "--rate=16000",
                "--channels=1",
                "--latency-msec=20",
                f"--device={device}",
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=errors,
            start_new_session=True,
            bufsize=0,
        ) as child,
    ):
        try:
            yield child.stdout, errors
        finally:
            child.terminate()
            try:
                child.wait(timeout=2)
            except subprocess.TimeoutExpired:
                child.kill()


def capture(directory, source, duration, announce):
    missing = _missing()
    if missing:
        raise RuntimeError(
            f"Recording requires {', '.join(missing)}. Install ffmpeg and pulseaudio-utils."
        )
    devices = _devices()
    names = ("mic", "system") if source == "both" else (source,)
    if "mic" in names and "mic" not in devices:
        raise RuntimeError(
            "No default microphone. Select an input other than an output monitor."
        )
    if "system" in names and "system" not in devices:
        raise RuntimeError(
            "No monitor for the default output. Check the default PulseAudio sink."
        )

    starts = {}
    audible = set()
    with ExitStack() as stack:
        streams = {}
        tracks = {}
        for name in names:
            pipe, errors = stack.enter_context(_stream(devices[name]))
            streams[pipe] = name, errors
        readers = list(streams)
        deadline = monotonic() + 10
        ready = False
        while True:
            timeout = None if deadline is None else max(0, deadline - monotonic())
            readable = (
                [] if timeout == 0 else select.select(readers, [], [], timeout)[0]
            )
            if not readable:
                if not ready:
                    raise RuntimeError(
                        "No audio data received. Check the selected devices and access."
                    )
                break
            if sys.stdin in readable:
                sys.stdin.readline()
                break
            for pipe in readable:
                name, errors = streams[pipe]
                chunk = pipe.read(65536)
                if not chunk:
                    errors.seek(0)
                    detail = errors.read().decode(errors="replace").strip()
                    raise RuntimeError(
                        f"{name} capture stopped. {detail or 'Check audio access.'}"
                    )
                if name not in starts:
                    # Timestamp the first sample, not the end of the first PCM packet.
                    starts[name] = monotonic() - len(chunk) / 32000
                    path = directory / f"{name}.s16le"
                    tracks[name] = stack.enter_context(path.open("xb"))
                tracks[name].write(chunk)
                if name not in audible and any(chunk):
                    audible.add(name)
            if not ready and len(starts) == len(names):
                ready = True
                deadline = None if duration is None else monotonic() + duration
                if announce:
                    announce(source)
                    readers.append(sys.stdin)

    warning = None
    if "system" in names and "system" not in audible:
        warning = "System audio was silent. Play audio through the default output while recording."
    elif "mic" in names and "mic" not in audible:
        warning = "Microphone was silent. Check the default input and mute settings."
    if not audible:
        raise RuntimeError(warning)
    first = min(starts.values())
    return {name: start - first for name, start in starts.items()}, warning
