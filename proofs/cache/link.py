"""Run after lake build, with vox installed in the active Python environment."""

import hashlib
import io
import os
import subprocess
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from vox import cache


def outcome(cached, offline, locked):
    data = b"weights"
    asset = {
        "name": "weights",
        "url": "https://example.invalid/weights",
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
    }
    route = SimpleNamespace(engine="test", pack=None)
    model = {"path": "test", "files": [asset]}
    with (
        tempfile.TemporaryDirectory() as root,
        patch.dict(os.environ, VOX_HOME=root),
        patch.dict(cache._MANIFEST["models"], test=model),
        patch.object(cache.urllib.request, "build_opener") as opener,
    ):
        path = Path(root) / "models" / "test" / "weights"
        path.parent.mkdir(parents=True)
        if cached:
            path.write_bytes(data)
        opener.return_value.open.return_value = io.BytesIO(data)

        def acquire(*args):
            if locked:
                path.write_bytes(data)

        with patch.object(cache.fcntl, "flock", acquire):
            try:
                _, changed = cache.ensure(route, offline=offline)
            except cache.MissingModelError:
                assert not path.exists() and not opener.called
                return "missing"
            assert path.read_bytes() == data and opener.called == changed
            return "downloaded" if changed else "unchanged"


if __name__ == "__main__":
    binary = Path(__file__).parent / ".lake/build/bin/cachePolicy"
    rows = subprocess.check_output([binary], text=True).splitlines()
    assert len(rows) == 20
    for row in rows[:8]:
        *inputs, expected = row.split()
        actual = outcome(*(value == "true" for value in inputs))
        assert actual == expected, (row, actual)
    for row in rows[8:]:
        partial, status, matches, expected = row.split()
        offset = 5 if partial == "true" else 0
        start = offset if matches == "true" else offset + 1
        actual = cache._transfer_action(offset, int(status), f"bytes {start}-9/10", 10)
        assert actual == expected, (row, actual)
    print("All 8 cache and 12 range decisions agree with Lean.")
