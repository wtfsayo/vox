"""Build distributable archives without workstation ownership or macOS xattrs."""

import gzip
import hashlib
import io
import subprocess
import tarfile
from pathlib import Path

from vox import __version__


def archive(path, files):
    with (
        path.open("wb") as raw,
        gzip.GzipFile(filename="", fileobj=raw, mode="wb", mtime=0) as stream,
        tarfile.open(fileobj=stream, mode="w") as out,
    ):
        for name, data in files:
            member = tarfile.TarInfo(name)
            member.mode = 0o755 if name.endswith((".dylib", "/vox-capture")) else 0o644
            member.size = len(data)
            out.addfile(member, io.BytesIO(data))


def main():
    subprocess.run(["uv", "build", "--python", "3.12", "-q"], check=True)
    dist = Path("dist")
    package = f"vox_local_asr-{__version__}"
    wheel = dist / f"{package}-py3-none-macosx_15_0_arm64.whl"
    source = dist / f"{package}.tar.gz"
    cleaned = source.with_suffix(".tmp")
    with tarfile.open(source) as sdist:
        archive(
            cleaned,
            (
                (item.name, sdist.extractfile(item).read())
                for item in sdist
                if item.isfile()
            ),
        )
    cleaned.replace(source)
    root = f"vox-{__version__}-macos-arm64"
    bundle = dist / f"{root}.tar.gz"
    files = [
        "LICENSE",
        "NOTICE",
        "README.md",
        "requirements.txt",
        "benchmarks/bench.py",
    ]
    archive(
        bundle,
        [(f"{root}/{name}", Path(name).read_bytes()) for name in files]
        + [(f"{root}/{wheel.name}", wheel.read_bytes())],
    )
    with (dist / "SHA256SUMS").open("w", encoding="utf-8") as checksums:
        for path in (wheel, bundle, source):
            with path.open("rb") as file:
                digest = hashlib.file_digest(file, "sha256").hexdigest()
            print(f"{digest}  {path.name}", file=checksums)


if __name__ == "__main__":
    main()
