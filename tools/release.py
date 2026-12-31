"""Build distributable archives without workstation ownership or macOS xattrs."""

import gzip
import hashlib
import io
import os
import subprocess
import tarfile
from pathlib import Path

from vox import __version__, runtime


def archive(path, files):
    with (
        path.open("wb") as raw,
        gzip.GzipFile(filename="", fileobj=raw, mode="wb", mtime=0) as stream,
        tarfile.open(fileobj=stream, mode="w") as out,
    ):
        for name, data in files:
            member = tarfile.TarInfo(name)
            member.mode = (
                0o755 if name.endswith((".dylib", ".so", "/vox-capture")) else 0o644
            )
            member.size = len(data)
            out.addfile(member, io.BytesIO(data))


def main():
    build = ["uv", "build", "--python", "3.12", "-q"]
    subprocess.run([*build, "--sdist"], check=True)
    dist = Path("dist")
    package = f"vox_local_asr-{__version__}"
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
    outputs = [source]
    files = ["LICENSE", "NOTICE", "README.md", "benchmarks/bench.py"]
    for target, platform in runtime.TARGETS.items():
        subprocess.run(
            [*build, "--wheel", "--out-dir", str(dist.resolve()), str(source)],
            env={**os.environ, "VOX_WHEEL_TARGET": target},
            check=True,
        )
        wheel = dist / f"{package}-py3-none-{target}.whl"
        root = f"vox-{__version__}-{platform}"
        bundle = dist / f"{root}.tar.gz"
        lock = (
            "requirements.txt" if platform == "macos-arm64" else "requirements-cpu.txt"
        )
        archive(
            bundle,
            [(f"{root}/{name}", Path(name).read_bytes()) for name in files]
            + [
                (f"{root}/requirements.txt", Path(lock).read_bytes()),
                (f"{root}/{wheel.name}", wheel.read_bytes()),
            ],
        )
        outputs.extend((wheel, bundle))
    with (dist / "SHA256SUMS").open("w", encoding="utf-8") as checksums:
        for path in outputs:
            with path.open("rb") as file:
                digest = hashlib.file_digest(file, "sha256").hexdigest()
            print(f"{digest}  {path.name}", file=checksums)


if __name__ == "__main__":
    main()
