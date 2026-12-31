"""Native files and inference backend for the running Python process."""

import platform
import sys
from pathlib import Path

LINUX = sys.platform == "linux"
ARCH = platform.machine().lower()
MLX = sys.platform == "darwin" and ARCH == "arm64"
TARGETS = {
    "macosx_15_0_arm64": "macos-arm64",
    "macosx_15_0_x86_64": "macos-amd64",
    "linux_aarch64": "linux-arm64",
    "linux_x86_64": "linux-amd64",
}
TARGET = f"macosx_15_0_{ARCH}" if sys.platform == "darwin" else f"{sys.platform}_{ARCH}"


def native_files(target):
    lib = Path(__file__).with_name("lib")
    if target != "macosx_15_0_arm64":
        lib = lib / target
    if target.startswith("linux_"):
        return (lib / "libtinyasr.so",)
    return lib / "libtinyasr.dylib", lib / "vox-capture"


NATIVE = native_files(TARGET)[0]
LIB = NATIVE.parent
