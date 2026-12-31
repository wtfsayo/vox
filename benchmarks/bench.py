#!/usr/bin/env python3
"""Run startup-inclusive offline Vox benchmarks; see --help for usage."""

import argparse
import hashlib
import json
import platform
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time
import unicodedata
from datetime import UTC, datetime
from pathlib import Path

PHRASE = "The quick brown fox jumps over the lazy dog."


def normalize(text):
    text = unicodedata.normalize("NFKC", text).casefold()
    return " ".join(
        "".join(
            " " if unicodedata.category(c).startswith("P") else c for c in text
        ).split()
    )


def distance(left, right):
    # Keep only one row of the edit-distance matrix.
    if len(left) < len(right):
        left, right = right, left
    previous = list(range(len(right) + 1))
    for i, a in enumerate(left, 1):
        current = [i]
        for j, b in enumerate(right, 1):
            current.append(
                min(current[-1] + 1, previous[j] + 1, previous[j - 1] + (a != b))
            )
        previous = current
    return previous[-1]


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def invoke(command):
    return subprocess.run(
        command, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False
    )


def cli_json(command):
    result = invoke(command)
    if result.returncode:
        raise RuntimeError(
            result.stderr.strip()
            or result.stdout.strip()
            or f"command exited {result.returncode}"
        )
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"Vox returned invalid JSON: {exc}") from exc


def chip_name():
    if platform.system() == "Linux":
        return platform.machine()
    result = invoke(["sysctl", "-n", "machdep.cpu.brand_string"])
    return result.stdout.strip() if result.returncode == 0 else platform.machine()


def positive_integer(value):
    try:
        number = int(value)
        if number > 0:
            return number
    except ValueError:
        pass
    raise argparse.ArgumentTypeError("must be a positive integer")


def main():
    parser = argparse.ArgumentParser(
        description="Benchmark installed Vox offline, including process startup. Without audio, use macOS say or FFmpeg's flite filter on Linux.",
        epilog="Fetch models before running, for example: vox fetch -l en -m parakeet. Results are appended to SQLite.",
    )
    parser.add_argument(
        "audio",
        nargs="?",
        type=Path,
        help="local audio or video file (default: generated English speech)",
    )
    parser.add_argument(
        "-l", "--language", default="en", help="Vox language (default: en)"
    )
    parser.add_argument(
        "-m",
        "--model",
        action="append",
        help="Vox engine; repeat to compare (default: language route)",
    )
    parser.add_argument(
        "-n",
        "--runs",
        type=positive_integer,
        default=3,
        help="timed invocations per model (default: 3)",
    )
    parser.add_argument(
        "-r",
        "--reference",
        type=Path,
        help="UTF-8 reference text for normalized character error rate",
    )
    parser.add_argument(
        "-d",
        "--database",
        type=Path,
        default=Path("benchmarks.sqlite3"),
        help="SQLite output (default: benchmarks.sqlite3)",
    )
    args = parser.parse_args()
    if args.audio is None and args.language.lower() not in ("en", "english"):
        parser.error(
            "the generated example is English; provide audio for another language"
        )
    if args.audio is not None and not args.audio.expanduser().is_file():
        parser.error("audio must be an existing local file")
    if args.model and len(set(args.model)) != len(args.model):
        parser.error("model flags must be distinct")

    with tempfile.TemporaryDirectory(prefix="vox-bench-") as temp:
        if args.audio is None:
            if platform.system() == "Linux":
                audio = Path(temp) / "example.wav"
                generated = invoke(
                    [
                        "ffmpeg",
                        "-nostdin",
                        "-v",
                        "error",
                        "-f",
                        "lavfi",
                        "-i",
                        f"flite=text={PHRASE}:voice=slt",
                        str(audio),
                    ]
                )
            else:
                audio = Path(temp) / "example.aiff"
                generated = invoke(
                    ["say", "-v", "Samantha", "-r", "175", "-o", str(audio), PHRASE]
                )
            if generated.returncode:
                raise RuntimeError(
                    generated.stderr.strip() or "could not generate example speech"
                )
        else:
            audio = args.audio.expanduser().resolve()
        reference = (
            args.reference.expanduser().read_text(encoding="utf-8")
            if args.reference
            else (PHRASE if args.audio is None else None)
        )
        reference = normalize(reference) if reference is not None else None
        if reference == "":
            raise ValueError("reference is empty after normalization")
        audio_hash = digest(audio)
        duration = invoke(
            [
                "ffprobe",
                "-v",
                "error",
                "-select_streams",
                "a:0",
                "-show_entries",
                "stream=duration",
                "-of",
                "csv=p=0",
                str(audio),
            ]
        )
        seconds = (
            float(duration.stdout.strip())
            if duration.stdout.strip() not in ("", "N/A")
            else None
        )
        version = cli_json(["vox", "--version", "--json"])["version"]
        models = args.model or [None]
        plans = []
        for model in models:
            command = [
                "vox",
                "transcribe",
                str(audio),
                "--language",
                args.language,
                "--offline",
                "--non-interactive",
                "--json",
            ]
            if model is not None:
                command += ["--model", model]
            plan = cli_json(command + ["--dry-run"])
            if not plan["model"]["cached"]:
                raise RuntimeError(
                    f"model {model or 'default'} is not cached; run vox fetch -l {args.language}"
                    + (f" -m {model}" if model else "")
                    + " first"
                )
            plans.append((model, command, plan))

        with sqlite3.connect(args.database.expanduser()) as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS benchmark_sessions (
                    id INTEGER PRIMARY KEY, started_utc TEXT NOT NULL,
                    audio_sha256 TEXT NOT NULL, reference_sha256 TEXT,
                    language TEXT NOT NULL, vox_version TEXT NOT NULL,
                    host_chip TEXT NOT NULL, host_os TEXT NOT NULL,
                    requested_runs INTEGER NOT NULL, generated_example INTEGER NOT NULL,
                    audio_seconds REAL
                );
                CREATE TABLE IF NOT EXISTS measurements (
                    session_id INTEGER NOT NULL REFERENCES benchmark_sessions(id),
                    requested_model TEXT, engine TEXT NOT NULL, model TEXT NOT NULL,
                    pack TEXT, run INTEGER NOT NULL, elapsed_seconds REAL NOT NULL,
                    exit_code INTEGER NOT NULL, cer REAL, error TEXT,
                    PRIMARY KEY (session_id, engine, model, pack, run)
                );
                CREATE TABLE IF NOT EXISTS summaries (
                    session_id INTEGER NOT NULL REFERENCES benchmark_sessions(id),
                    requested_model TEXT, engine TEXT NOT NULL, model TEXT NOT NULL,
                    pack TEXT, successful_runs INTEGER NOT NULL, failed_runs INTEGER NOT NULL,
                    mean_seconds REAL, median_seconds REAL, min_seconds REAL, max_seconds REAL,
                    mean_cer REAL
                );
            """)
            session = db.execute(
                "INSERT INTO benchmark_sessions VALUES (NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (
                    datetime.now(UTC).isoformat(),
                    audio_hash,
                    hashlib.sha256(reference.encode("utf-8")).hexdigest()
                    if reference is not None
                    else None,
                    args.language,
                    version,
                    chip_name(),
                    f"{platform.system()} {platform.mac_ver()[0] or platform.release()}",
                    args.runs,
                    int(args.audio is None),
                    seconds,
                ),
            ).lastrowid
            db.commit()
            print(
                f"Session {session} | Vox {version} | audio SHA-256 {audio_hash}",
                flush=True,
            )
            print(
                "Offline, process-startup-inclusive wall time; no warm-up runs.",
                flush=True,
            )
            failed = False
            for requested, command, plan in plans:
                engine = plan["engine"]
                model_id = plan["model"]["model"]
                pack = plan["model"]["pack"]
                times, cers = [], []
                failures = 0
                print(
                    f"\n{requested or 'default'} -> {engine}"
                    + (f" / {pack}" if pack else ""),
                    flush=True,
                )
                for run in range(1, args.runs + 1):
                    start = time.perf_counter()
                    result = invoke(command)
                    elapsed = time.perf_counter() - start
                    cer = None
                    error = None
                    if result.returncode == 0:
                        try:
                            value = json.loads(result.stdout)
                            transcript = value["transcript"]
                            if value["outcome"] != "transcribed" or not isinstance(
                                transcript, str
                            ):
                                raise ValueError("missing transcript")
                            if reference is not None:
                                cer = distance(reference, normalize(transcript)) / len(
                                    reference
                                )
                            times.append(elapsed)
                            if cer is not None:
                                cers.append(cer)
                        except (ValueError, KeyError, TypeError):
                            error = "invalid Vox transcription response"
                    else:
                        error = "Vox invocation failed; see stderr"
                        if result.stderr.strip():
                            print(result.stderr.strip(), file=sys.stderr, flush=True)
                    if error:
                        failures += 1
                        failed = True
                    db.execute(
                        "INSERT INTO measurements VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                        (
                            session,
                            requested,
                            engine,
                            model_id,
                            pack,
                            run,
                            elapsed,
                            result.returncode,
                            cer,
                            error,
                        ),
                    )
                    db.commit()
                    print(
                        f"  run {run}: {elapsed:.3f}s"
                        + (f"  CER {cer:.3f}" if cer is not None else "")
                        + (f"  FAILED: {error}" if error else ""),
                        flush=True,
                    )
                db.execute(
                    "INSERT INTO summaries VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    (
                        session,
                        requested,
                        engine,
                        model_id,
                        pack,
                        len(times),
                        failures,
                        statistics.mean(times) if times else None,
                        statistics.median(times) if times else None,
                        min(times) if times else None,
                        max(times) if times else None,
                        statistics.mean(cers) if cers else None,
                    ),
                )
                db.commit()
                if times:
                    median = statistics.median(times)
                    speed = f" | {seconds / median:.1f}x real time" if seconds else ""
                    print(
                        f"  median {median:.3f}s{speed} | {len(times)}/{args.runs} succeeded",
                        flush=True,
                    )
            print(f"\nResults: {args.database}")
            return 1 if failed else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, KeyError, sqlite3.Error) as exc:
        print(f"benchmark: {exc}", file=sys.stderr)
        sys.exit(1)
