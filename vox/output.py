"""Output serialization and safe transcript persistence."""

import contextlib
import ctypes
import json
import os
import sys
import tempfile
from pathlib import Path


def emit(value, *, stream=None, compact=False):
    stream = stream or sys.stdout
    pretty = stream.isatty() and not compact
    json.dump(
        value,
        stream,
        ensure_ascii=False,
        indent=2 if pretty else None,
        separators=None if pretty else (",", ":"),
    )
    stream.write("\n")


@contextlib.contextmanager
def quiet_libraries():
    """Keep native and Python library output out of the CLI protocol."""
    sys.stdout.flush()
    sys.stderr.flush()
    saved = [os.dup(1), os.dup(2)]
    try:
        with open(os.devnull, "w") as sink:
            os.dup2(sink.fileno(), 1)
            os.dup2(sink.fileno(), 2)
            with contextlib.redirect_stdout(sink), contextlib.redirect_stderr(sink):
                yield
    finally:
        ctypes.CDLL(None).fflush(None)
        os.dup2(saved[0], 1)
        os.dup2(saved[1], 2)
        for fd in saved:
            os.close(fd)


def write_transcript(path: Path, text: str):
    """Publish a complete file only if the destination does not exist."""
    name = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=path.parent, prefix=".vox-", delete=False
        ) as temp:
            name = temp.name
            temp.write(text.rstrip() + "\n")
            temp.flush()
            os.fsync(temp.fileno())
        os.link(name, path)
    finally:
        if name is not None:
            os.unlink(name)
