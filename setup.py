import os
import runpy
from pathlib import Path

from setuptools import setup

runtime = runpy.run_path("vox/runtime.py")
target = os.environ.get("VOX_WHEEL_TARGET", runtime["TARGET"])
if target not in runtime["TARGETS"]:
    raise SystemExit("Vox supports macOS and Linux on ARM64 and AMD64.")

files = runtime["native_files"](target)
for path in files:
    if not path.is_file():
        raise SystemExit(f"Missing {path.name}. Rebuild native files for {target}.")
artifacts = [str(path.relative_to(Path("vox"))) for path in files]
setup(
    options={"bdist_wheel": {"plat_name": target}},
    package_data={"vox": ["*.json", "lib/TinyASR-LICENSE", *artifacts]},
)
