"""Offline, non-mutating checks for a Vox installation."""

import json
import os
import platform
import shutil
import subprocess
import sys

from . import runtime
from .cache import home
from .recording import permissions

_DEPENDENCIES = ("onnxruntime", "numpy") + (
    ("mlx_audio", "mlx_whisper", "mlx.core", "parakeet_mlx")
    if runtime.MLX
    else ("sherpa_onnx",)
)
_SYMBOLS = (
    "tinyasr_load_file",
    "tinyasr_set_para_file",
    "tinyasr_set_threads",
    "tinyasr_file_new",
    "tinyasr_file_push",
    "tinyasr_file_next",
    "tinyasr_file_finish",
    "tinyasr_file_free",
    "tinyasr_free",
)


def _child(code, *args):
    try:
        result = subprocess.run(
            [sys.executable, "-I", "-B", "-c", code, *args],
            env={**os.environ, "HF_HUB_OFFLINE": "1"},
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=30,
            check=False,
        )
        if result.returncode != 0:
            return None
        return json.loads(result.stdout.strip().splitlines()[-1])
    except (OSError, subprocess.TimeoutExpired, ValueError, IndexError):
        return None


def _dependencies():
    return _child(
        "import importlib, json, sys\n"
        "results = {}\n"
        "for name in sys.argv[1:]:\n"
        "    try:\n"
        "        importlib.import_module(name)\n"
        "        results[name] = True\n"
        "    except Exception:\n"
        "        results[name] = False\n"
        "print(json.dumps(results))\n",
        *_DEPENDENCIES,
    )


def _metal():
    return (
        _child(
            "import json\n"
            "import mlx.core as mx\n"
            "a = mx.ones((1,), stream=mx.gpu)\n"
            "mx.eval(a)\n"
            "print(json.dumps(True))\n"
        )
        is True
    )


def _native():
    path = runtime.NATIVE
    if not path.is_file():
        return False
    return (
        _child(
            "import ctypes, json, sys\n"
            "lib = ctypes.CDLL(sys.argv[1])\n"
            "for name in sys.argv[2:]:\n"
            "    getattr(lib, name)\n"
            "print(json.dumps(True))\n",
            str(path),
            *_SYMBOLS,
        )
        is True
    )


def _storage():
    try:
        existing = home()
        while not existing.exists() and existing != existing.parent:
            existing = existing.parent
        writable = existing.is_dir() and os.access(existing, os.W_OK | os.X_OK)
        free = shutil.disk_usage(existing).free if existing.is_dir() else None
        return writable, free
    except (OSError, RuntimeError, ValueError):
        return False, None


def diagnose():
    """Return installation checks without downloading or writing files."""
    checks = []

    def add(name, passed, detail, fix, *, optional=False):
        checks.append(
            {
                "name": name,
                "status": "ok" if passed else ("optional" if optional else "error"),
                "detail": detail,
                "fix": None if passed else fix,
            }
        )

    if runtime.LINUX:
        add("Linux", True, platform.release(), None)
    else:
        version = platform.mac_ver()[0]
        try:
            mac_ok = platform.system() == "Darwin" and tuple(
                map(int, version.split("."))
            ) >= (15,)
        except ValueError:
            mac_ok = False
        add(
            "macOS",
            mac_ok,
            version or platform.system(),
            "Upgrade to macOS 15 or later.",
        )
    arch_ok = platform.machine().lower() in ("arm64", "aarch64", "x86_64")
    add(
        "architecture",
        arch_ok,
        platform.machine(),
        "Install a native ARM64 or AMD64 Python.",
    )
    python_ok = sys.version_info >= (3, 12)
    add(
        "Python",
        python_ok,
        platform.python_version(),
        "Install Python 3.12 or later and reinstall Vox.",
    )

    dependencies = _dependencies()
    for name in _DEPENDENCIES:
        passed = isinstance(dependencies, dict) and dependencies.get(name) is True
        add(
            name,
            passed,
            f"{name} import "
            + ("succeeded." if passed else "failed or could not be checked."),
            "Reinstall Vox and its Python dependencies.",
        )
    if runtime.MLX:
        metal_ok = _metal()
        add(
            "MLX Metal",
            metal_ok,
            "MLX Metal execution " + ("succeeded." if metal_ok else "failed."),
            "Use native Apple Silicon Python and reinstall Vox and MLX.",
        )
    for executable in ("ffmpeg", "ffprobe"):
        found = shutil.which(executable) is not None
        add(
            executable,
            found,
            f"{executable} " + ("is available." if found else "was not found."),
            "Install FFmpeg, including ffprobe, and make it available on PATH.",
        )
    native_ok = _native()
    add(
        "TinyASR",
        native_ok,
        "Packaged TinyASR library "
        + (
            "loaded with required symbols."
            if native_ok
            else "could not be loaded with required symbols."
        ),
        "Reinstall Vox from a package built for this operating system and CPU.",
    )
    capture = permissions()
    if runtime.LINUX:
        for key, label in (("input", "microphone"), ("system", "system audio")):
            available = capture is not None and capture[key]
            add(
                label,
                available,
                f"Default {label} " + ("available." if available else "unavailable."),
                "Install ffmpeg and pulseaudio-utils. Check the default source and sink with pactl info.",
                optional=True,
            )
    elif capture is None:
        add(
            "recorder",
            False,
            "Recorder unavailable.",
            "Reinstall Vox for recording.",
            optional=True,
        )
    else:
        add(
            "microphone",
            capture["input"] and capture["mic"] == "authorized",
            f"Microphone permission: {capture['mic']}."
            if capture["input"]
            else "No default input.",
            "Check Sound > Input and Privacy & Security > Microphone in System Settings.",
            optional=True,
        )
        add(
            "recorder",
            True,
            "Core Audio helper available. macOS checks audio-only access at recording time.",
            None,
        )
    whisper_ok = shutil.which("whisper-cli") is not None
    add(
        "whisper-cli",
        whisper_ok,
        "whisper-cli "
        + (
            "is available."
            if whisper_ok
            else "is not installed; the optional CPU Whisper route is unavailable."
        ),
        "Install whisper-cli to use the CPU Whisper route.",
        optional=True,
    )
    writable, free = _storage()
    add(
        "VOX_HOME",
        writable,
        "Vox storage "
        + (
            "is writable or can be created."
            if writable
            else "is not writable or cannot be created."
        ),
        "Choose a writable VOX_HOME or correct its directory permissions.",
    )
    disk_ok = free is not None and free > 0
    add(
        "disk",
        disk_ok,
        f"{free / 2**30:.1f} GiB available for models."
        if disk_ok
        else "No free space detected.",
        "Check the Vox storage volume and free disk space.",
    )
    return {"ok": all(check["status"] != "error" for check in checks), "checks": checks}
