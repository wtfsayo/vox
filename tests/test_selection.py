import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from vox import cli, languages, selection


class SelectionTests(unittest.TestCase):
    def setUp(self):
        self.cached = set()
        self.enterContext(patch("vox.selection._pressure", return_value=False))
        self.enterContext(patch("vox.doctor._metal", return_value=True))
        self.enterContext(patch("vox.doctor._storage", return_value=(True, 10**10)))
        self.enterContext(patch("vox.cache.plan", side_effect=self.plan))

    def plan(self, route):
        cached = route.engine in self.cached
        return {
            "cached": cached,
            "missing": [] if cached else ["weights"],
            "downloadBytes": 0
            if cached
            else 40_000_000
            if route.engine == "tinyasr"
            else 900_000_000,
        }

    def invoke(self, *args):
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = cli.main([*args, "--json"])
        return code, json.loads((stderr if code else stdout).getvalue())

    def test_low_space_chooses_smaller_download_but_never_changes_pin(self):
        with patch("vox.doctor._storage", return_value=(True, 40_000_000)):
            code, plan = self.invoke("fetch", "--dry-run")
            self.assertEqual((code, plan["engine"]), (0, "tinyasr"))
            self.assertIn(
                "space", plan["selection"]["skipped"][plan["selection"]["preferred"]]
            )
            code, error = self.invoke("fetch", "-m", "parakeet", "--dry-run")
            self.assertEqual(code, 1)
            self.assertIn("space", error["message"])
            self.cached.add("parakeet")
            code, plan = self.invoke("fetch", "-m", "parakeet", "--dry-run")
            self.assertEqual((code, plan["engine"]), (0, "parakeet"))

    def test_offline_replay_and_saved_audio_survive_pressure_change(self):
        self.cached.add("parakeet")
        code, plan = self.invoke("record", "--offline", "--dry-run")
        self.assertEqual((code, plan["engine"]), (0, "parakeet"))
        replay = plan["selection"]["replay"]
        with (
            patch("vox.selection._pressure", side_effect=[False, True]) as pressure,
            patch("vox.recording.record", return_value=(Path("saved.wav"), None)),
            patch(
                "vox.cache.ensure", side_effect=cli.cache.MissingModelError("removed")
            ),
        ):
            code, error = self.invoke("record", "--offline", "--duration", "1", *replay)
        self.assertEqual(code, 1)
        self.assertEqual(pressure.call_count, 1)
        self.assertEqual(
            error["next"][0]["argv"],
            [
                "vox",
                "transcribe",
                "saved.wav",
                "-l",
                "en",
                "-m",
                "parakeet",
                "--offline",
            ],
        )
        self.assertEqual(
            error["next"][1]["argv"], ["vox", "fetch", "-l", "en", "-m", "parakeet"]
        )

    def test_offline_pin_is_not_substituted_before_capture(self):
        self.cached.add("parakeet")
        with patch("vox.recording.record") as record:
            code, error = self.invoke(
                "record", "--duration", "1", "--offline", "-m", "tinyasr"
            )
        self.assertEqual(code, 1)
        record.assert_not_called()
        self.assertEqual(error["next"][0]["argv"][-2:], ["-m", "tinyasr"])

    @unittest.skipUnless(languages.MLX, "Apple Silicon only")
    def test_metal_failure_does_not_take_down_native_or_fake_detection(self):
        self.cached.update(("tinyasr", "nano"))
        with patch("vox.doctor._metal", return_value=False) as probe:
            code, plan = self.invoke("fetch", "--offline", "--dry-run")
            self.assertEqual((code, plan["engine"]), (0, "tinyasr"))
            self.assertEqual(plan["selection"]["skipped"]["nano"], "Metal unavailable")
            probe.assert_called_once()
            for args in (("-m", "nano"), ("-l", "auto")):
                code, error = self.invoke("fetch", "--offline", "--dry-run", *args)
                self.assertEqual(code, 1)
                self.assertIn("Metal", error["message"])

    def test_pressure_never_forces_unsupported_language(self):
        with patch("vox.selection._pressure", return_value=True):
            code, plan = self.invoke("fetch", "--dry-run")
            self.assertEqual((code, plan["engine"]), (0, "tinyasr"))
            for args in (("-l", "sw"), ("-m", "parakeet"), ("-l", "auto")):
                code, error = self.invoke("fetch", "--dry-run", *args)
                self.assertEqual(code, 1)
                self.assertIn("memory", error["message"])

    def test_linux_parent_cgroup_limits_available_memory(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp)
            (proc / "meminfo").write_text("MemAvailable: 10000000 kB\n")
            (proc / "self").mkdir()
            (proc / "self/cgroup").write_text("0::/parent/child\n")
            parent = proc / "parent"
            (parent / "child").mkdir(parents=True)
            (parent / "child/memory.max").write_text("max")
            (parent / "memory.max").write_text("2000000000")
            (parent / "memory.current").write_text("1900000000")
            self.assertEqual(selection._linux_available(proc, proc), 100000000)
