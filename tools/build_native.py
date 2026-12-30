"""Rebuild the bundled Apple Silicon library from pinned upstream sources."""

import os
import platform
import subprocess
import tempfile
from pathlib import Path

from vox import cache


def build():
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise SystemExit("Build on an Apple Silicon Mac.")
    libdir = Path(cache.__file__).with_name("lib")
    libdir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".tinyasr-", dir=libdir) as directory:
        work = Path(directory)
        for source in cache._MANIFEST["native"]:
            cache._download(source, work / source["name"])
        output = work / "libtinyasr.dylib"
        command = [
            "rustc",
            "--edition=2024",
            "--crate-name",
            "tinyasr",
            "--crate-type",
            "cdylib",
            "--cfg",
            'feature="std"',
            "--cfg",
            'feature="c-api"',
            "-C",
            "opt-level=3",
            "-C",
            "lto=thin",
            "-C",
            "codegen-units=1",
            "-C",
            "panic=abort",
            "-C",
            "strip=symbols",
            "--remap-path-prefix",
            f"{Path.home()}=/build",
            "src/lib.rs",
            "-o",
            output.name,
        ]
        subprocess.run(
            command,
            cwd=work,
            check=True,
            env={**os.environ, "MACOSX_DEPLOYMENT_TARGET": "15.0"},
        )
        subprocess.run(["codesign", "--force", "--sign", "-", output], check=True)
        os.replace(work / "LICENSE", libdir / "TinyASR-LICENSE")
        os.replace(output, libdir / output.name)


if __name__ == "__main__":
    build()
