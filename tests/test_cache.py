import gzip
import hashlib
import io
import os
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

from vox import cache


class CacheIntegrityTests(unittest.TestCase):
    def test_same_size_corruption_is_not_reused(self):
        data = b"original"
        asset = {
            "name": "weights",
            "size": len(data),
            "sha256": hashlib.sha256(data).hexdigest(),
        }
        route = SimpleNamespace(engine="example", pack=None)
        manifest = {"models": {"example": {"path": "example", "files": [asset]}}}
        with (
            tempfile.TemporaryDirectory() as directory,
            mock.patch.dict(os.environ, {"VOX_HOME": directory}),
            mock.patch.object(cache, "_MANIFEST", manifest),
        ):
            path = Path(directory) / "models" / "example" / "weights"
            path.parent.mkdir(parents=True)
            path.write_bytes(data)
            cache.ensure(route, offline=True)
            replacement = path.with_suffix(".new")
            replacement.write_bytes(b"tampered")
            replacement.replace(path)
            with self.assertRaises(cache.MissingModelError):
                cache.ensure(route, offline=True)

    def test_invalid_downloads_are_not_accepted_offline(self):
        expected = b"complete model data"
        cases = [
            ("truncated", expected, expected[:-1], False),
            ("wrong digest", expected, b"x" * len(expected), False),
            ("invalid gzip", b"not gzip data", b"not gzip data", True),
        ]
        for label, declared, received, compressed in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as directory:
                asset = {
                    "name": "model.bin",
                    "url": "https://example.invalid/model",
                    "size": len(declared),
                    "sha256": hashlib.sha256(declared).hexdigest(),
                    "gzip": compressed,
                }
                manifest = {
                    "models": {"test-engine": {"path": "test", "files": [asset]}}
                }
                route = SimpleNamespace(engine="test-engine", pack=None)
                opener = mock.Mock()
                opener.open.return_value = io.BytesIO(received)
                with (
                    mock.patch.dict(os.environ, {"VOX_HOME": directory}),
                    mock.patch.object(cache, "_MANIFEST", manifest),
                    mock.patch.object(
                        cache.urllib.request, "build_opener", return_value=opener
                    ),
                ):
                    with self.assertRaises(RuntimeError):
                        cache.ensure(route)
                    self.assertFalse(cache.plan(route)["cached"])
                    self.assertFalse(
                        (Path(directory) / "models" / "test" / "model.bin").exists()
                    )
                    with self.assertRaises(cache.MissingModelError):
                        cache.ensure(route, offline=True)
                    self.assertEqual(opener.open.call_count, 1)


class DownloadResumeTests(unittest.TestCase):
    class Response(io.BytesIO):
        def __init__(self, data, status=200, content_range=None):
            super().__init__(data)
            self.status = status
            self.headers = {}
            if content_range is not None:
                self.headers["Content-Range"] = content_range

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.data = b"verified model bytes"
        self.asset = {
            "name": "weights",
            "url": "https://example.invalid/weights",
            "size": len(self.data),
            "sha256": hashlib.sha256(self.data).hexdigest(),
        }
        self.target = Path(self.directory.name) / "weights"
        self.partial = self.target.with_name(
            f".weights.{self.asset['sha256']}.vox-part"
        )

    def download(self, responses, progress=None):
        opener = mock.Mock()
        opener.open.side_effect = responses
        with mock.patch.object(
            cache.urllib.request, "build_opener", return_value=opener
        ):
            cache._download(self.asset, self.target, progress=progress)
        return opener

    def test_interrupted_stream_resumes_and_reports_offsets(self):
        class Interrupted(self.Response):
            def read(self, size=-1):
                data = super().read(5)
                if not data:
                    raise ConnectionResetError("interrupted")
                return data

        events = []
        with self.assertRaisesRegex(RuntimeError, "Download failed"):
            self.download(
                [Interrupted(self.data[:5])], lambda *args: events.append(args)
            )
        self.assertEqual(self.partial.read_bytes(), self.data[:5])
        response = self.Response(
            self.data[5:], 206, f"bytes 5-{len(self.data) - 1}/{len(self.data)}"
        )
        opener = self.download([response], lambda *args: events.append(args))
        self.assertEqual(opener.open.call_args.args[0].get_header("Range"), "bytes=5-")
        self.assertEqual(self.target.read_bytes(), self.data)
        self.assertFalse(self.partial.exists())
        self.assertEqual(events[0], ("weights", 0, len(self.data)))
        self.assertIn(("weights", 5, len(self.data)), events)
        self.assertEqual(events[-1], ("weights", len(self.data), len(self.data)))

    def test_ignored_and_invalid_ranges_restart_without_appending(self):
        for status, content_range in (
            (200, None),
            (206, f"bytes 4-{len(self.data) - 1}/{len(self.data)}"),
            (206, f"bytes 5-{len(self.data) - 1}/*"),
        ):
            with self.subTest(status=status, content_range=content_range):
                self.target.unlink(missing_ok=True)
                self.partial.write_bytes(self.data[:5])
                responses = (
                    [self.Response(self.data)]
                    if status == 200
                    else [
                        self.Response(self.data[5:], status, content_range),
                        self.Response(self.data),
                    ]
                )
                opener = self.download(responses)
                self.assertEqual(self.target.read_bytes(), self.data)
                self.assertEqual(opener.open.call_count, len(responses))
                if status == 206:
                    self.assertIsNone(opener.open.call_args.args[0].get_header("Range"))

    def test_damaged_partial_retries_from_zero(self):
        self.partial.write_bytes(b"wrong")
        opener = self.download(
            [
                self.Response(
                    self.data[5:], 206, f"bytes 5-{len(self.data) - 1}/{len(self.data)}"
                ),
                self.Response(self.data),
            ]
        )
        self.assertEqual(opener.open.call_count, 2)
        self.assertIsNone(opener.open.call_args.args[0].get_header("Range"))
        self.assertEqual(self.target.read_bytes(), self.data)

    def test_unsatisfiable_range_restarts(self):
        self.partial.write_bytes(self.data[:5])
        error = cache.urllib.error.HTTPError(
            self.asset["url"], 416, "Range Not Satisfiable", {}, None
        )
        opener = self.download([error, self.Response(self.data)])
        self.assertEqual(opener.open.call_count, 2)
        self.assertIsNone(opener.open.call_args.args[0].get_header("Range"))
        self.assertEqual(self.target.read_bytes(), self.data)

    def test_complete_damaged_partial_is_replaced(self):
        self.partial.write_bytes(b"x" * len(self.data))
        self.download([self.Response(self.data)])
        self.assertEqual(self.target.read_bytes(), self.data)

    def test_ensure_reports_progress_and_cached_call_is_silent(self):
        manifest = {"models": {"example": {"path": "example", "files": [self.asset]}}}
        route = SimpleNamespace(engine="example", pack=None)
        opener = mock.Mock()
        opener.open.return_value = self.Response(self.data)
        events = []
        with (
            mock.patch.dict(os.environ, {"VOX_HOME": self.directory.name}),
            mock.patch.object(cache, "_MANIFEST", manifest),
            mock.patch.object(
                cache.urllib.request, "build_opener", return_value=opener
            ),
        ):
            path, installed = cache.ensure(
                route, progress=lambda *args: events.append(args)
            )
            self.assertTrue(installed)
            self.assertEqual((path / "weights").read_bytes(), self.data)
            self.assertEqual(events[0], ("weights", 0, len(self.data)))
            self.assertEqual(events[-1], ("weights", len(self.data), len(self.data)))
            events.clear()
            self.assertEqual(
                cache.ensure(route, progress=lambda *args: events.append(args)),
                (path, False),
            )
            self.assertEqual(events, [])

    def test_bad_digest_is_removed_and_next_call_can_retry(self):
        with self.assertRaisesRegex(RuntimeError, "Integrity"):
            self.download([self.Response(b"x" * len(self.data))])
        self.assertFalse(self.partial.exists())
        self.download([self.Response(self.data)])
        self.assertEqual(self.target.read_bytes(), self.data)

    def test_resumes_compressed_bytes_and_cleans_up(self):
        compressed = gzip.compress(self.data)
        self.asset.update(
            size=len(compressed),
            sha256=hashlib.sha256(compressed).hexdigest(),
            gzip=True,
        )
        self.partial = self.target.with_name(
            f".weights.{self.asset['sha256']}.vox-part"
        )
        self.partial.write_bytes(compressed[:5])
        self.download(
            [
                self.Response(
                    compressed[5:],
                    206,
                    f"bytes 5-{len(compressed) - 1}/{len(compressed)}",
                )
            ]
        )
        self.assertEqual(self.target.read_bytes(), self.data)
        self.assertFalse(self.partial.exists())

    def test_tinyasr_plan_excludes_native_library(self):
        assets = [
            {"name": name, "size": 1, "sha256": "0" * 64}
            for name in ("hi.tzf", "silero_vad.onnx", "tinypar.tpar")
        ]
        manifest = {"models": {"tinyasr": {"path": "tinyasr", "files": assets}}}
        with (
            mock.patch.dict(os.environ, {"VOX_HOME": self.directory.name}),
            mock.patch.object(cache, "_MANIFEST", manifest),
        ):
            info = cache.plan(SimpleNamespace(engine="tinyasr", pack="hi"))
        self.assertEqual(info["downloadBytes"], 3)
        self.assertEqual(info["missing"], [asset["name"] for asset in assets])


if __name__ == "__main__":
    unittest.main()
