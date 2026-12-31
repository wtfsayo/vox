"""Command-line interface for local transcription."""

import argparse
import math
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path
from urllib.parse import urlsplit

from . import __version__, cache, languages, recording, selection
from .output import emit, quiet_libraries, write_transcript


class UsageError(Exception):
    def __init__(self, message, recovery=None):
        super().__init__(message)
        self.recovery = recovery


class Terminated(Exception):
    pass


class Once(argparse.Action):
    def __init__(self, option_strings, dest, **kwargs):
        if kwargs.pop("boolean", False):
            kwargs["nargs"] = 0
        super().__init__(option_strings, dest, **kwargs)

    def __call__(self, parser, namespace, values, option_string=None):
        seen = getattr(namespace, "_seen_options", set())
        if self.dest in seen:
            namespace._repeated_option = self.option_strings[-1]
        seen.add(self.dest)
        namespace._seen_options = seen
        setattr(namespace, self.dest, True if self.nargs == 0 else values)


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise UsageError(message)


COMMANDS = {
    "record": "Record the default microphone and system audio, then transcribe",
    "transcribe": "Transcribe a local audio or video file",
    "languages": "List language routes, with the top 70 by speaker count first",
    "models": "List model and language-pack cache plans",
    "fetch": "Download the model needed for a language",
    "doctor": "Check this Mac, installed engines and model storage offline",
}
OPTIONS = {
    "source": {
        "name": "--source",
        "short": None,
        "type": "string",
        "valueHint": "SOURCE",
        "default": "both",
        "acceptedValues": list(recording.SOURCES),
        "repeatable": False,
        "deprecated": False,
    },
    "duration": {
        "name": "--duration",
        "short": None,
        "type": "number",
        "valueHint": "SECONDS",
        "default": None,
        "acceptedValues": None,
        "repeatable": False,
        "deprecated": False,
    },
    "language": {
        "name": "--language",
        "short": "-l",
        "type": "string",
        "valueHint": "LANGUAGE",
        "default": "en",
        "acceptedValues": None,
        "repeatable": False,
        "deprecated": False,
    },
    "mode": {
        "name": "--mode",
        "short": None,
        "type": "string",
        "valueHint": "MODE",
        "default": None,
        "acceptedValues": list(languages.MODES),
        "repeatable": False,
        "deprecated": False,
    },
    "ranked": {
        "name": "--ranked",
        "short": None,
        "type": "boolean",
        "valueHint": None,
        "default": False,
        "acceptedValues": None,
        "repeatable": False,
        "deprecated": False,
    },
    "model": {
        "name": "--model",
        "short": "-m",
        "type": "string",
        "valueHint": "MODEL",
        "default": None,
        "acceptedValues": list(languages.ENGINES),
        "repeatable": False,
        "deprecated": False,
    },
    "output": {
        "name": "--output",
        "short": "-o",
        "type": "string",
        "valueHint": "PATH",
        "default": None,
        "acceptedValues": None,
        "repeatable": False,
        "deprecated": False,
    },
    "offline": {
        "name": "--offline",
        "short": None,
        "type": "boolean",
        "valueHint": None,
        "default": False,
        "acceptedValues": None,
        "repeatable": False,
        "deprecated": False,
    },
    "dry_run": {
        "name": "--dry-run",
        "short": None,
        "type": "boolean",
        "valueHint": None,
        "default": False,
        "acceptedValues": None,
        "repeatable": False,
        "deprecated": False,
    },
    "json": {
        "name": "--json",
        "short": None,
        "type": "boolean",
        "valueHint": None,
        "default": False,
        "acceptedValues": None,
        "repeatable": False,
        "deprecated": False,
    },
    "fields": {
        "name": "--fields",
        "short": None,
        "type": "string",
        "valueHint": "FIELDS",
        "default": None,
        "acceptedValues": None,
        "repeatable": False,
        "deprecated": False,
    },
    "non_interactive": {
        "name": "--non-interactive",
        "short": None,
        "type": "boolean",
        "valueHint": None,
        "default": False,
        "acceptedValues": None,
        "repeatable": False,
        "deprecated": False,
    },
    "help": {
        "name": "--help",
        "short": "-h",
        "type": "boolean",
        "valueHint": None,
        "default": False,
        "acceptedValues": None,
        "repeatable": False,
        "deprecated": False,
    },
    "version": {
        "name": "--version",
        "short": "-v",
        "type": "boolean",
        "valueHint": None,
        "default": False,
        "acceptedValues": None,
        "repeatable": False,
        "deprecated": False,
    },
}
COMMON = ["json", "fields", "non_interactive", "help", "version"]
TRANSCRIPTION = ["language", "mode", "model", "output", "offline", "dry_run"] + COMMON
ALLOWED = {
    "record": ["source", "duration"] + TRANSCRIPTION,
    "transcribe": TRANSCRIPTION,
    "fetch": ["language", "mode", "model", "offline", "dry_run"] + COMMON,
    "languages": ["ranked", "mode"] + COMMON,
    "models": COMMON,
    "doctor": COMMON,
}
SCHEMAS = {
    "transcribe": {
        "outcome": "string",
        "language": "string",
        "engine": "string",
        "model": "object",
        "selection": "object",
        "note": "string|null",
        "output": "string|null",
        "transcript": "string|null",
    },
    "fetch": {
        "outcome": "string",
        "language": "string",
        "engine": "string",
        "model": "object",
        "selection": "object",
        "note": "string|null",
    },
    "languages": {"languages": "array"},
    "models": {"models": "array"},
    "doctor": {"ok": "boolean", "checks": "array"},
}
SCHEMAS["record"] = {
    **SCHEMAS["transcribe"],
    "source": "string",
    "recording": "string|null",
    "duration": "number|null",
}


def parser():
    p = Parser(prog="vox", add_help=False, allow_abbrev=False)
    p.add_argument("words", nargs="*")
    for key, option in OPTIONS.items():
        names = [name for name in (option["short"], option["name"]) if name]
        boolean = option["type"] == "boolean"
        p.add_argument(
            *names,
            dest=key,
            action=Once,
            boolean=boolean,
            default=False if boolean else None,
        )
    p.add_argument("--all", action=Once, boolean=True, default=False)
    return p


def help_document(command=None):
    options = list(OPTIONS) if command is None else ALLOWED[command]
    return {
        "path": ["vox"] + ([command] if command else []),
        "summary": COMMANDS[command] if command else "Transcribe speech locally",
        "subcommands": [
            {"path": ["vox", name], "summary": summary}
            for name, summary in COMMANDS.items()
        ]
        if command is None
        else [],
        "arguments": (
            [
                {
                    "name": "file",
                    "type": "string",
                    "required": True,
                    "description": "Local media path or - for stdin",
                }
            ]
            if command == "transcribe"
            else []
        ),
        "options": [OPTIONS[key] for key in options],
        "lifecycle": None,
        "resultSchema": SCHEMAS.get(command, {}),
    }


def show_help(command, as_json, all_commands=False):
    if as_json:
        emit(
            {"commands": [help_document()] + [help_document(c) for c in COMMANDS]}
            if all_commands
            else help_document(command)
        )
        return
    if command is None:
        print(
            "Usage: vox                    Record a meeting (interactive only)\n"
            "       vox <file> [options]\n       vox <command> [options]\nTranscribe speech locally\n\nCommands:"
        )
        for name, summary in COMMANDS.items():
            print(f"  {name:14} {summary}")
        print("\nUse vox help <command> for command help.")
    else:
        suffix = " <file>" if command == "transcribe" else ""
        print(f"Usage: vox {command}{suffix} [options]\n{COMMANDS[command]}")
    keys = list(OPTIONS) if command is None else ALLOWED[command]
    descriptions = {
        "source": "Record both (default), mic, or system",
        "duration": "Stop after this many seconds (record only)",
        "language": "Language code or name (default: en)",
        "mode": "Prefer TinyASR (fast) or Parakeet (quality)",
        "ranked": "Show only the top 70 languages (vox languages)",
        "model": "Force an engine instead of using --mode",
        "output": "Write a new file, or - for stdout",
        "offline": "Fail if model files are missing",
        "dry_run": "Show the plan without downloading or transcribing",
        "json": "Output JSON",
        "fields": "Select comma-separated top-level JSON fields",
        "non_interactive": "Never prompt",
        "help": "Show help",
        "version": "Show version",
    }
    print("\nOptions:")
    for key in keys:
        item = OPTIONS[key]
        label = (item["short"] + ", " if item["short"] else "") + item["name"]
        if item["valueHint"]:
            label += " <" + item["valueHint"] + ">"
        print(f"  {label:27} {descriptions[key]}")
    if command == "record":
        print(
            "\nExamples:\n  vox record --source mic -l es --mode fast\n"
            "  vox record --source system -l auto --duration 60 --json\n\n"
            "  Press Enter to stop. Scripts and JSON require --duration.\n"
            "  System audio includes other apps. Get consent before recording.\n"
            "  Vox keeps audio in VOX_HOME/recordings. -o sets the transcript path."
        )
    if command in (None, "transcribe"):
        print(
            "\nExamples:\n  Transcribe Spanish with a small pack\n    vox recording.wav -l es --mode fast\n\n  Send a French transcript to a script\n    vox recording.wav -l fr --mode quality --json\n\nNotes:\n  Use - as the file to read piped media from stdin. Without --output, local\n  files produce a new adjacent .txt file; stdin and JSON create no file."
        )
    elif command == "fetch":
        print(
            "\nExamples:\n  Preview a Japanese download\n    vox fetch -l ja --mode fast --dry-run\n\n  Prepare German for offline use\n    vox fetch -l de --mode quality"
        )
    if command in (None, "transcribe", "record", "fetch", "languages"):
        print(
            "\n  If the preferred engine lacks a language, Vox uses its usual route.\n"
            "  Compare routes with vox languages --ranked --mode quality --json.\n"
            "  Use -l auto for Whisper detection instead of a language preference.\n"
            "  --dry-run --json explains runtime and cache choices in selection.\n"
            "  Use -l CODE -m ENGINE to pin a plan. A pin never switches engines."
        )
    if command in (None, "transcribe", "record", "fetch", "models"):
        print(
            "\n  Models download on first use; use vox models to inspect cache plans.\n"
            "  Use --offline to require cached files, or vox fetch to prepare them.\n"
            "  --model accepts: " + ", ".join(languages.ENGINES) + ".\n"
            "  VOX_HOME sets the cache directory (default: ~/.local/share/vox).\n"
            "  FFmpeg (ffmpeg and ffprobe) is required for transcription.\n"
            "  Run vox doctor to check the installation. TinyASR is bundled.\n"
            "  The whisper-cpu engine requires whisper-cli from whisper.cpp."
        )


def select_fields(value, fields):
    if fields is None:
        return value
    names = fields.split(",")
    valid = list(value)
    if any(not name or name not in value for name in names) or len(set(names)) != len(
        names
    ):
        raise UsageError(
            "--fields must contain distinct fields from: " + ", ".join(valid)
        )
    return {name: value[name] for name in names}


def validate_output(destination, source):
    if destination is None:
        return
    if source is not None and destination.resolve() == source.resolve():
        raise UsageError("output must not overwrite the source file")
    if os.path.lexists(destination):
        raise UsageError(f"output already exists: {destination}")
    if not destination.parent.is_dir():
        raise UsageError(f"output directory does not exist: {destination.parent}")
    if not os.access(destination.parent, os.W_OK):
        raise UsageError(f"output directory is not writable: {destination.parent}")


def validate_media(source):
    try:
        result = subprocess.run(
            [
                "ffprobe",
                "-v",
                "error",
                "-select_streams",
                "a:0",
                "-show_entries",
                "stream=index",
                "-of",
                "csv=p=0",
                str(source),
            ],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            check=False,
        )
    except FileNotFoundError as exc:
        raise RuntimeError(
            "ffprobe is required to validate media; install FFmpeg"
        ) from exc
    if result.returncode != 0 or not result.stdout.strip():
        raise UsageError(f"no readable audio stream in: {source}")


def next_step(argv):
    return [{"command": shlex.join(argv), "argv": argv}]


def _progress():
    last = None

    def report(name, received, total):
        nonlocal last
        percent = 100 * received // total
        step = name, percent // 10
        if last == step:
            return
        last = step
        print(f"  {name}: {percent}% ({received:,}/{total:,} bytes)", file=sys.stderr)

    return report


def _record_options(args):
    source = "both" if args.source is None else args.source
    if source not in recording.SOURCES:
        raise UsageError("--source must be both, mic, or system")
    duration = None
    if args.duration is not None:
        try:
            duration = float(args.duration)
        except ValueError:
            raise UsageError("--duration requires seconds") from None
        if not math.isfinite(duration) or not 0 < duration <= 86400:
            raise UsageError(
                "--duration must be greater than 0 and at most 86400 seconds"
            )
    interactive = sys.stdin.isatty() and not (args.non_interactive or args.json)
    if not interactive and duration is None and not args.dry_run:
        raise UsageError(
            "noninteractive recording requires --duration", ["vox", "help", "record"]
        )
    return source, duration, interactive


def run(args):
    words = args.words
    if words and words[0] == "help":
        if len(words) > 2 or (len(words) == 2 and words[1] not in COMMANDS):
            raise UsageError("unknown help command", ["vox", "--help"])
        if args.all and len(words) != 1:
            raise UsageError("--all is only valid with root help")
        show_help(words[1] if len(words) == 2 else None, args.json, args.all)
        return
    if args.all:
        raise UsageError("--all is only valid with vox help")
    command = words[0] if words and words[0] in COMMANDS else "transcribe"
    operands = words[1:] if words and words[0] in COMMANDS else words
    if args.help:
        if words and (words[0] not in COMMANDS or len(words) > 1):
            raise UsageError("unknown help command", ["vox", "--help"])
        show_help(command if words and words[0] in COMMANDS else None, args.json)
        return
    if args.version:
        emit({"version": __version__}) if args.json else print(__version__)
        return
    if getattr(args, "_repeated_option", None):
        raise UsageError(f"option repeated: {args._repeated_option}")
    for key in OPTIONS:
        if key not in ALLOWED[command] and getattr(args, key) not in (None, False):
            raise UsageError(f"{OPTIONS[key]['name']} is not valid for {command}")
    if args.fields is not None and not args.json:
        raise UsageError("--fields requires --json")
    if command == "transcribe" and len(operands) != 1:
        raise UsageError("transcribe requires one local media file, or - for stdin")
    if command != "transcribe" and operands:
        raise UsageError(f"{command} does not accept positional arguments")
    if args.fields is not None:
        select_fields({field: None for field in SCHEMAS[command]}, args.fields)
    if command == "doctor":
        from .doctor import diagnose

        value = diagnose()
        if args.json:
            if not value["ok"]:
                emit(
                    {
                        "status": "error",
                        "reason": "diagnostics_failed",
                        "message": "Required checks failed. See data.checks for fixes.",
                        "next": [],
                        "data": value,
                    },
                    stream=sys.stderr,
                    compact=True,
                )
            else:
                emit(select_fields(value, args.fields))
        else:
            for check in value["checks"]:
                print(f"{check['status']:8} {check['name']}: {check['detail']}")
                if check["fix"]:
                    print(f"         {check['fix']}")
        return 0 if value["ok"] else 1
    if command == "languages":
        try:
            rows = languages.languages(mode=args.mode, ranked=args.ranked)
        except ValueError as exc:
            raise UsageError(str(exc), ["vox", "help", "languages"]) from exc
        value = {"languages": rows}
    elif command == "models":
        with quiet_libraries():
            value = {"models": cache.plans()}
    else:
        try:
            route = languages.resolve(
                "en" if args.language is None else args.language,
                args.model,
                mode=args.mode,
            )
        except ValueError as exc:
            recovery = (
                ["vox", "languages"]
                if "language" in str(exc).lower()
                else ["vox", "models"]
            )
            raise UsageError(str(exc), recovery) from exc
        with ExitStack() as stack:
            source = None
            destination = None
            if command == "record":
                inputs, duration, interactive = _record_options(args)
                if args.output and args.output != "-":
                    destination = Path(args.output).expanduser()
                    validate_output(destination, None)
            if command == "transcribe":
                filename = operands[0]
                if filename != "-":
                    if urlsplit(filename).scheme and "://" in filename:
                        raise UsageError(
                            "URLs are not supported; provide a local media file"
                        )
                    source = Path(filename).expanduser().resolve()
                    if not source.is_file():
                        raise UsageError(
                            f"media file does not exist or is not a regular file: {source}"
                        )
                if args.output and args.output != "-":
                    destination = Path(args.output).expanduser()
                elif args.output is None and filename != "-" and not args.json:
                    destination = source.with_suffix(".txt")
                validate_output(destination, source)
                if filename == "-":
                    if sys.stdin.isatty():
                        raise UsageError("stdin must be piped when the media file is -")
                    directory = stack.enter_context(
                        tempfile.TemporaryDirectory(prefix="vox-")
                    )
                    source = Path(directory) / "input"
                    with source.open("wb") as stream:
                        shutil.copyfileobj(sys.stdin.buffer, stream)
                validate_media(source)
            with quiet_libraries():
                route, plan, decision = selection.select(
                    route, pinned=args.model is not None, offline=args.offline
                )
            args.route = route
            value = {
                "outcome": "planned",
                "selection": decision,
                "language": route.code,
                "engine": route.engine,
                "model": plan,
                "note": route.note,
            }
            if command != "fetch":
                value.update(
                    output=str(destination) if destination else None, transcript=None
                )
            if command == "record":
                value.update(source=inputs, duration=duration, recording=None)
                if not args.dry_run:
                    if args.offline and not plan["cached"]:
                        raise cache.MissingModelError(
                            "Model not cached: " + ", ".join(plan["missing"])
                        )
                    if not args.json:
                        print(
                            "Starting recorder. Record only with consent.",
                            file=sys.stderr,
                            flush=True,
                        )
                    source, warning = recording.record(inputs, duration, interactive)
                    value["recording"] = str(source)
                    args.recording = source
                    if warning:
                        value["note"] = " ".join(filter(None, (value["note"], warning)))
                    if not args.json:
                        print(f"Audio saved: {source}", file=sys.stderr)
                    if args.output is None and not args.json:
                        destination = source.with_suffix(".txt")
                        value["output"] = str(destination)
            if not args.json:
                target = route.engine + (f" / {route.pack}" if route.pack else "")
                print(f"Engine: {target}", file=sys.stderr)
                for engine, why in decision["skipped"].items():
                    print(f"Skipped {engine}: {why}.", file=sys.stderr)
                if value["note"]:
                    print(value["note"], file=sys.stderr)
                if not args.dry_run and not plan["cached"] and not args.offline:
                    print(
                        f"Model files to fetch: {plan['downloadBytes']:,} bytes",
                        file=sys.stderr,
                    )
            if not args.dry_run:
                model_path, installed = cache.ensure(
                    route,
                    offline=args.offline,
                    progress=None if args.json else _progress(),
                )
                value["model"] = cache.plan(route)
                if command != "fetch":
                    if not args.json:
                        print("Transcribing...", file=sys.stderr)
                    with quiet_libraries():
                        from . import engines

                        text = engines.transcribe(source, route, model_path).strip()
                if command == "fetch":
                    value["outcome"] = "downloaded" if installed else "unchanged"
                else:
                    if not text:
                        raise RuntimeError(
                            "No speech recognized. Check the recording and language."
                        )
                    if destination is not None:
                        write_transcript(destination, text)
                    value.update(
                        outcome="transcribed",
                        transcript=text if args.json or destination is None else None,
                    )
    if args.json:
        emit(select_fields(value, args.fields))
    elif command in ("languages", "models"):
        rows = value[command]
        if rows:
            tty = sys.stdout.isatty()
            keys = (
                ["rank", "code", "name", "engine", "pack"]
                if tty and command == "languages"
                else ["model", "pack", "cached", "downloadBytes"]
                if tty
                else list(rows[0])
            )
            cells = [
                ["" if row.get(key) is None else str(row[key]) for key in keys]
                for row in rows
            ]
            if tty:
                widths = [max(map(len, column)) for column in zip(keys, *cells)]
                terminal_width = shutil.get_terminal_size().columns
                if sum(widths) + 2 * (len(widths) - 1) <= terminal_width:
                    for row in [keys, *cells]:
                        print(
                            "  ".join(
                                cell.ljust(width) for cell, width in zip(row, widths)
                            ).rstrip()
                        )
                else:
                    for row in [keys, *cells]:
                        print("  ".join(row))
            else:
                for row in [keys, *cells]:
                    print("\t".join(row))
    elif args.dry_run:
        print(
            f"{value['engine']}\t{value['model']['path']}\t{value['model']['downloadBytes']} bytes to download"
        )
    elif command == "fetch":
        print(value["model"]["path"])
    elif destination is not None:
        print(destination)
    else:
        print(value["transcript"])


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    json_mode = "--json" in argv[: argv.index("--") if "--" in argv else len(argv)]
    args = None
    previous = signal.getsignal(signal.SIGTERM)

    def interrupted(signum, frame):
        raise Terminated

    signal.signal(signal.SIGTERM, interrupted)
    try:
        if not argv:
            if not (sys.stdin.isatty() and sys.stdout.isatty() and sys.stderr.isatty()):
                raise UsageError(
                    "use vox record --duration SECONDS or vox - for piped media"
                )
            argv = ["record"]
        args = parser().parse_intermixed_args(argv)
        return run(args) or 0
    except BrokenPipeError:
        try:
            sys.stdout.close()
        except BrokenPipeError:
            pass
        return 0
    except KeyboardInterrupt:
        message, code, kind, recovery = "Canceled.", 130, "canceled", []
    except Terminated:
        message, code, kind, recovery = "Terminated.", 143, "canceled", []
    except UsageError as exc:
        message, code, kind = str(exc), 2, "invalid_input"
        recovery = next_step(exc.recovery or ["vox", "--help"])
    except cache.MissingModelError as exc:
        message, code, kind = str(exc), 1, "missing_model"
        route = args.route
        recovery = next_step(["vox", "fetch", "-l", route.code, "-m", route.engine])
    except (RuntimeError, OSError, ValueError) as exc:
        message, code, kind = str(exc), 1, "operation_failed"
        recovery = next_step(["vox", "doctor"])
    finally:
        signal.signal(signal.SIGTERM, previous)
    message = re.sub(r"[A-Za-z][A-Za-z0-9+.-]*://\S+", "<URL>", message)
    saved_audio = getattr(args, "recording", None)
    if saved_audio:
        route = args.route
        retry = [
            "vox",
            "transcribe",
            str(saved_audio),
            "-l",
            route.code,
            "-m",
            route.engine,
        ]
        if args.offline:
            retry.append("--offline")
        recovery = next_step(retry) + recovery
    if json_mode:
        emit(
            {
                "status": "error",
                "reason": kind,
                "message": message,
                "next": recovery,
                "data": {"recording": str(saved_audio)} if saved_audio else {},
            },
            stream=sys.stderr,
            compact=True,
        )
    else:
        print(f"Error: {message}", file=sys.stderr)
        if recovery:
            print(f"  {recovery[0]['command']}", file=sys.stderr)
    return code
