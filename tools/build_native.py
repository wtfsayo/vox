"""Rebuild the TinyASR library from pinned upstream sources."""

import os
import subprocess
import tempfile
from pathlib import Path

from vox import cache, runtime


def build():
    libdir = runtime.LIB
    libdir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".tinyasr-", dir=libdir) as directory:
        work = Path(directory)
        for source in cache._MANIFEST["native"]:
            cache._download(source, work / source["name"])
        output = work / runtime.NATIVE.name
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
            "--target",
            ("aarch64" if runtime.ARCH in ("arm64", "aarch64") else "x86_64")
            + ("-unknown-linux-gnu" if runtime.LINUX else "-apple-darwin"),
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
            f"{work.resolve()}=/build",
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
        if not runtime.LINUX:
            subprocess.run(["codesign", "--force", "--sign", "-", output], check=True)
        os.replace(
            work / "LICENSE", Path(cache.__file__).with_name("lib") / "TinyASR-LICENSE"
        )
        os.replace(output, libdir / output.name)


if __name__ == "__main__":
    build()
