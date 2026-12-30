"""Build the bundled Apple Silicon meeting recorder with the macOS SDK."""

import os
import platform
import subprocess
import tempfile
from pathlib import Path


def build():
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise SystemExit("Build on an Apple Silicon Mac.")
    root = Path(__file__).resolve().parents[1]
    libdir = root / "vox" / "lib"
    libdir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".capture-", dir=libdir) as directory:
        output = Path(directory) / "vox-capture"
        command = [
            "xcrun",
            "swiftc",
            "-target",
            "arm64-apple-macosx15.0",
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
