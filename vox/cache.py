import fcntl
import gzip
import hashlib
import http.client
import json
import os
import shutil
import tempfile
import urllib.error
import urllib.request
import zlib
from pathlib import Path
from types import SimpleNamespace

from .languages import MLX_ONLY
from .runtime import MLX


class MissingModelError(RuntimeError):
    pass


_MANIFEST = json.loads(
    Path(__file__).with_name("manifest.json").read_text(encoding="utf-8")
)
if not MLX:
    models = _MANIFEST["models"]
    models.update(
        json.loads(
            Path(__file__).with_name("cpu_models.json").read_text(encoding="utf-8")
        )
    )
    for engine in MLX_ONLY:
        del models[engine]


def home():
    return Path(os.environ.get("VOX_HOME", "~/.local/share/vox")).expanduser().resolve()


def _assets(route):
    model = _MANIFEST["models"][route.engine]
    files = model["files"]
    if route.engine == "tinyasr":
        files = [
            f
            for f in files
            if f["name"] in (f"{route.pack}.tzf", "silero_vad.onnx", "tinypar.tpar")
        ]
        if len(files) != 3:
            raise ValueError(f"Unknown TinyASR pack: {route.pack}")
    return model, files


def _target(root, engine, model, asset):
    if engine == "whisper-cpu":
        return root / "models" / model["path"]
    return root / "models" / model["path"] / asset["name"]


_LEGACY = {
    "en-ru-uk.tzf": (
        38257705,
        "78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69",
        "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53",
    ),
    "hi-mr-ur.tzf": (
        42916681,
        "8b936c34c4aa1857425c016e5e304db87419129d3509835fd539ade5ddd4a133",
        "e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed",
    ),
    "silero_vad.onnx": (
        2204103,
        "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31",
        "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13",
    ),
    "tinypar.tpar": (
        809036,
        "0a1d94dd4580a67ba3a38946ff66681e2640bf02e411604410a12b6103896ac9",
        "cc84c450dd4e4fd84932e09f1e4154cced22ce2026a2e949d26ceeca072a4d50",
    ),
}
_verified = set()


def _hasher(asset):
    if asset.get("sha256"):
        return hashlib.sha256()
    return hashlib.sha1(f"blob {asset['size']}\0".encode())


def _receipt_path(path):
    return path.with_name(f".{path.name}.vox-receipt")


def _fingerprint(stat, asset):
    return {
        "asset": asset.get("sha256") or asset["blob"],
        "size": stat.st_size,
        "mtime_ns": stat.st_mtime_ns,
        "ctime_ns": stat.st_ctime_ns,
        "inode": stat.st_ino,
        "device": stat.st_dev,
    }


def _write_receipt(path, fingerprint):
    tmp = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=path.parent, prefix=".vox-", delete=False
        ) as out:
            tmp = Path(out.name)
            json.dump(fingerprint, out)
        os.replace(tmp, _receipt_path(path))
        tmp = None
    finally:
        if tmp is not None:
            tmp.unlink(missing_ok=True)


def _present(path, asset, *, record=False):
    try:
        stat = path.stat()
        if not path.is_file():
            return False
        fingerprint = _fingerprint(stat, asset)
        try:
            with _receipt_path(path).open(encoding="utf-8") as receipt:
                if json.load(receipt) == fingerprint:
                    return True
        except (OSError, ValueError):
            pass
        compressed = asset.get("gzip")
        if compressed:
            legacy = _LEGACY.get(asset["name"])
            if (
                not legacy
                or stat.st_size != legacy[0]
                or fingerprint["asset"] != legacy[2]
            ):
                return False
            expected = legacy[1]
        else:
            if stat.st_size != asset["size"]:
                return False
            expected = fingerprint["asset"]
        key = (str(path), *fingerprint.values())
        if key not in _verified:
            with path.open("rb") as source:
                digest = hashlib.file_digest(source, lambda: _hasher(asset)).hexdigest()
            if digest != expected or _fingerprint(path.stat(), asset) != fingerprint:
                return False
            _verified.add(key)
        if record:
            try:
                _write_receipt(path, fingerprint)
            except OSError:
                pass
        return True
    except FileNotFoundError:
        return False


def plan(route):
    root = home()
    model, files = _assets(route)
    missing = [
        f for f in files if not _present(_target(root, route.engine, model, f), f)
    ]
    names = [f["name"] for f in missing]
    size = sum(f["size"] for f in missing)
    return {
        "model": route.engine,
        "pack": route.pack,
        "path": str(root / "models" / model["path"]),
        "cached": not names,
        "downloadBytes": size,
        "missing": names,
    }


def plans():
    result = []
    for engine, model in _MANIFEST["models"].items():
        packs = (
            [f["name"][:-4] for f in model["files"] if f["name"].endswith(".tzf")]
            if engine == "tinyasr"
            else [None]
        )
        result.extend(plan(SimpleNamespace(engine=engine, pack=pack)) for pack in packs)
    return result


class _HTTPSRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not newurl.startswith("https://"):
            raise RuntimeError("Refusing an insecure download redirect")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _transfer_action(offset, status, content_range, total):
    if offset and status == 206:
        if content_range == f"bytes {offset}-{total - 1}/{total}":
            return "append"
        return "restart"
    return "replace" if status == 200 else "reject"


def _receive(asset, partial, offset, digest, report):
    total = asset["size"]
    headers = {"User-Agent": "vox"}
    if offset:
        headers["Range"] = f"bytes={offset}-"
    opener = urllib.request.build_opener(_HTTPSRedirect())
    request = urllib.request.Request(asset["url"], headers=headers)
    try:
        response = opener.open(request, timeout=60)
    except urllib.error.HTTPError as exc:
        if not offset or exc.code != 416:
            raise
        exc.close()
        return False

    with response:
        action = _transfer_action(
            offset,
            getattr(response, "status", 200),
            getattr(response, "headers", {}).get("Content-Range"),
            total,
        )
        if action == "restart":
            return False
        if action == "reject":
            raise RuntimeError(f"Unexpected response for {asset['name']}")
        if action == "replace" and offset:
            offset = 0
            digest = _hasher(asset)
        report(offset)
        with partial.open("ab" if offset else "wb") as out:
            while chunk := response.read(1024 * 1024):
                offset += len(chunk)
                if offset > total:
                    partial.unlink()
                    raise RuntimeError(f"Integrity check failed for {asset['name']}")
                out.write(chunk)
                digest.update(chunk)
                report(offset)
    if offset < total:
        raise RuntimeError(
            f"Download incomplete for {asset['name']}. Run the same command to resume."
        )
    return digest.hexdigest() == (asset.get("sha256") or asset["blob"])


def _download(asset, destination, *, progress=None):
    if not asset["url"].startswith("https://"):
        raise RuntimeError("Refusing an insecure download")
    destination.parent.mkdir(parents=True, exist_ok=True)
    expected = asset.get("sha256") or asset["blob"]
    partial = destination.with_name(f".{destination.name}.{expected}.vox-part")
    total = asset["size"]

    def report(count):
        if progress is not None:
            progress(asset["name"], count, total)

    if partial.is_symlink():
        raise RuntimeError(f"Invalid partial file for {asset['name']}")
    offset = partial.stat().st_size if partial.exists() else 0
    if offset > total:
        partial.unlink()
        offset = 0
    while True:
        digest = _hasher(asset)
        if offset:
            with partial.open("rb") as source:
                digest = hashlib.file_digest(source, lambda: _hasher(asset))
        if offset == total:
            valid = digest.hexdigest() == expected
        else:
            try:
                valid = _receive(asset, partial, offset, digest, report)
            except (
                urllib.error.URLError,
                http.client.HTTPException,
                ConnectionError,
                TimeoutError,
            ) as exc:
                raise RuntimeError(
                    f"Download failed for {asset['name']}. Run the same command to resume."
                ) from exc
        if valid:
            break
        partial.unlink(missing_ok=True)
        if not offset:
            raise RuntimeError(f"Integrity check failed for {asset['name']}")
        # A corrupt prefix or a mismatched range permits one clean attempt.
        offset = 0

    unpacked = None
    try:
        if asset.get("gzip"):
            with tempfile.NamedTemporaryFile(
                dir=destination.parent, prefix=".vox-", delete=False
            ) as out:
                unpacked = Path(out.name)
                try:
                    with gzip.open(partial, "rb") as source:
                        shutil.copyfileobj(source, out, 1024 * 1024)
                except (OSError, EOFError, zlib.error) as exc:
                    partial.unlink(missing_ok=True)
                    raise RuntimeError(
                        f"Decompression failed for {asset['name']}"
                    ) from exc
            os.replace(unpacked, destination)
            unpacked = None
            partial.unlink(missing_ok=True)
        else:
            os.replace(partial, destination)
        _write_receipt(destination, _fingerprint(destination.stat(), asset))
        report(total)
    finally:
        if unpacked is not None:
            unpacked.unlink(missing_ok=True)


def ensure(route, *, offline=False, progress=None) -> tuple[Path, bool]:
    info = plan(route)
    if info["cached"]:
        model, files = _assets(route)
        root = home()
        if all(
            _present(_target(root, route.engine, model, asset), asset, record=True)
            for asset in files
        ):
            return Path(info["path"]), False
        info = plan(route)
    if offline:
        raise MissingModelError("Model not cached: " + ", ".join(info["missing"]))
    root = home()
    root.mkdir(parents=True, exist_ok=True)
    installed = False
    with (root / ".install.lock").open("a+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        model, files = _assets(route)
        for asset in files:
            target = _target(root, route.engine, model, asset)
            if not _present(target, asset, record=True):
                _download(asset, target, progress=progress)
                installed = True
    return Path(info["path"]), installed
