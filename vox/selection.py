"""Choose one executable route before downloading weights or recording."""

import ctypes
import shutil
from importlib.util import find_spec
from pathlib import Path

from . import cache, doctor, languages, runtime


def _linux_available(proc=Path("/proc"), root=Path("/sys/fs/cgroup")):
    limits = []
    try:
        for line in (proc / "meminfo").read_text().splitlines():
            if line.startswith("MemAvailable:"):
                limits.append(int(line.split()[1]) * 1024)
                break
    except (OSError, ValueError):
        pass
    try:
        for line in (proc / "self/cgroup").read_text().splitlines():
            if line.startswith("0::/") and ".." not in Path(line[4:]).parts:
                group = root / line[4:].lstrip("/")
                while True:
                    maximum = group / "memory.max"
                    if (
                        maximum.is_file()
                        and (value := maximum.read_text().strip()) != "max"
                    ):
                        limits.append(
                            int(value) - int((group / "memory.current").read_text())
                        )
                    if group == root:
                        break
                    group = group.parent
    except (OSError, ValueError):
        pass
    return min(limits, default=None)


def _pressure():
    if runtime.LINUX:
        available = _linux_available()
        return available is not None and available < 1024**3
    level = ctypes.c_int()
    size = ctypes.c_size_t(ctypes.sizeof(level))
    result = ctypes.CDLL(None).sysctlbyname(
        b"kern.memorystatus_vm_pressure_level",
        ctypes.byref(level),
        ctypes.byref(size),
        None,
        0,
    )
    return result == 0 and level.value > 1


def _runtime_error(engine, metal):
    if engine == "tinyasr":
        return None if runtime.NATIVE.is_file() else "TinyASR library missing"
    if engine == "whisper-cpu":
        return None if shutil.which("whisper-cli") else "whisper-cli missing"
    if engine == "omni":
        package = "onnxruntime"
    elif not runtime.MLX:
        package = "sherpa_onnx"
    else:
        if not metal():
            return "Metal unavailable"
        if engine in ("nano", "qwen"):
            package = "mlx_audio"
        elif engine in ("parakeet", "ultra"):
            package = "parakeet_mlx"
        else:
            package = "mlx_whisper"
    return None if find_spec(package) else f"{package} missing"


def _candidates(preferred, pinned):
    yield preferred
    if pinned or preferred.code == "auto":
        return
    entry = languages._by_code[preferred.code]
    for engine in (
        "nano",
        "parakeet",
        "tinyasr",
        "ultra",
        "whisper",
        "qwen",
        "omni",
        "whisper-tiny",
        "whisper-cpu",
    ):
        if engine != preferred.engine and engine in languages.ENGINES:
            route = languages._route(entry, engine)
            if route:
                yield route


def eligible(usable, cached, offline, fits):
    return usable and (cached or (not offline and fits))


def select(preferred, *, pinned, offline):
    pressure = _pressure()
    writable, free = doctor._storage()
    metal_ok = None

    def metal():
        nonlocal metal_ok
        if metal_ok is None:
            metal_ok = doctor._metal()
        return metal_ok

    skipped = {}
    missing = None
    for route in _candidates(preferred, pinned):
        engine = route.engine
        if pressure and engine != "tinyasr":
            skipped[engine] = "low memory headroom"
            continue
        plan = cache.plan(route)
        cached = plan["cached"]
        fits = writable and free is not None and plan["downloadBytes"] <= free
        problem = _runtime_error(engine, metal)
        if eligible(not problem, cached, offline, fits):
            break
        if problem:
            skipped[engine] = problem
        elif not offline:
            skipped[engine] = "insufficient writable cache space"
        else:
            if missing is None:
                missing = route, plan
            skipped[engine] = "not cached"
    else:
        if missing is None:
            details = "; ".join(f"{engine}: {why}" for engine, why in skipped.items())
            raise RuntimeError(f"No usable model for {preferred.name}. {details}.")
        route, plan = missing
        del skipped[route.engine]
    return (
        route,
        plan,
        {
            "target": runtime.TARGET,
            "preferred": preferred.engine,
            "pinned": pinned,
            "offline": offline,
            "skipped": skipped,
            "replay": ["-l", route.code, "-m", route.engine],
        },
    )
