"""Build the meeting recorder with the macOS SDK."""

import os
import platform
import subprocess
import tempfile
from pathlib import Path

from vox import runtime


def build():
    if platform.system() != "Darwin":
        raise SystemExit("Build the Core Audio recorder on macOS.")
    root = Path(__file__).resolve().parents[1]
    libdir = runtime.LIB
    libdir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".capture-", dir=libdir) as directory:
        output = Path(directory) / "vox-capture"
        command = [
            "xcrun",
            "swiftc",
            "-target",
            f"{runtime.ARCH}-apple-macosx15.0",
            "-Osize",
            "-file-prefix-map",
            f"{root}=/build",
            "tools/Capture.swift",
            "-o",
            output,
        ]
        for arg in ("-sectcreate", "__TEXT", "__info_plist", "tools/CaptureInfo.plist"):
            command.extend(["-Xlinker", arg])
        subprocess.run(command, cwd=root, check=True)
        subprocess.run(["xcrun", "strip", "-x", output], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", output], check=True)
        os.replace(output, libdir / output.name)


if __name__ == "__main__":
    build()
