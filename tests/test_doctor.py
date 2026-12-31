import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from vox import doctor


class DoctorTests(unittest.TestCase):
    def diagnose_with(
        self,
        *,
        dependencies=None,
        metal=True,
        native=True,
        commands=None,
        storage=(True, 100),
        version="15.0",
        machine="arm64",
        mic="authorized",
        has_input=True,
    ):
        if dependencies is None:
            dependencies = dict.fromkeys(doctor._DEPENDENCIES, True)
        if commands is None:
            commands = {"ffmpeg", "ffprobe", "whisper-cli"}
        with (
            mock.patch.object(doctor.runtime, "LINUX", False),
            mock.patch.object(doctor.runtime, "MLX", machine == "arm64"),
            mock.patch.object(doctor.platform, "system", return_value="Darwin"),
            mock.patch.object(
                doctor.platform, "mac_ver", return_value=(version, ("", "", ""), "")
            ),
            mock.patch.object(doctor.platform, "machine", return_value=machine),
            mock.patch.object(doctor, "_dependencies", return_value=dependencies),
            mock.patch.object(doctor, "_metal", return_value=metal),
            mock.patch.object(doctor, "_native", return_value=native),
            mock.patch.object(doctor, "_storage", return_value=storage),
            mock.patch.object(
                doctor, "permissions", return_value={"input": has_input, "mic": mic}
            ),
            mock.patch.object(
                doctor.shutil,
                "which",
                side_effect=lambda name: name if name in commands else None,
            ),
        ):
            return doctor.diagnose()

    def test_success_is_json_safe_and_optional_tool_is_not_required(self):
        result = self.diagnose_with(commands={"ffmpeg", "ffprobe"})
        self.assertTrue(result["ok"])
        self.assertEqual(json.loads(json.dumps(result)), result)
        checks = {item["name"]: item for item in result["checks"]}
        self.assertEqual(checks["whisper-cli"]["status"], "optional")
        self.assertIsNotNone(checks["whisper-cli"]["fix"])
        self.assertTrue(
            all(
                set(item) == {"name", "status", "detail", "fix"}
                for item in result["checks"]
            )
        )
        self.assertTrue(
            all(
                item["fix"] is None
                for item in result["checks"]
                if item["status"] == "ok"
            )
        )

    def test_required_failures_are_reported_independently(self):
        deps = dict.fromkeys(doctor._DEPENDENCIES, True)
        deps["onnxruntime"] = False
        result = self.diagnose_with(
            dependencies=deps,
            metal=False,
            native=False,
            commands={"ffmpeg"},
            storage=(False, 0),
            version="14.7",
            machine="i386",
        )
        checks = {item["name"]: item for item in result["checks"]}
        self.assertFalse(result["ok"])
        for name in (
            "macOS",
            "architecture",
            "onnxruntime",
            "ffprobe",
            "TinyASR",
            "VOX_HOME",
            "disk",
        ):
            with self.subTest(name=name):
                self.assertEqual(checks[name]["status"], "error")
                self.assertTrue(checks[name]["fix"])
        self.assertEqual(checks["ffmpeg"]["status"], "ok")
        self.assertEqual(checks["whisper-cli"]["status"], "optional")

    def test_metal_is_required_only_for_apple_silicon(self):
        for machine, expected in [("arm64", False), ("x86_64", True)]:
            with self.subTest(machine=machine):
                result = self.diagnose_with(machine=machine, metal=False)
                self.assertEqual(result["ok"], expected)
                failures = [
                    c["name"] for c in result["checks"] if c["status"] == "error"
                ]
                self.assertEqual(failures, [] if expected else ["MLX Metal"])

    def test_unavailable_mic_does_not_block_files_or_system_audio(self):
        for mic, has_input, detail in (
            ("denied", True, "denied"),
            ("authorized", False, "No default input"),
        ):
            with self.subTest(mic=mic, has_input=has_input):
                result = self.diagnose_with(mic=mic, has_input=has_input)
                checks = {item["name"]: item for item in result["checks"]}
                self.assertTrue(result["ok"])
                self.assertEqual(checks["microphone"]["status"], "optional")
                self.assertIn(detail, checks["microphone"]["detail"])
                self.assertEqual(checks["recorder"]["status"], "ok")

    def test_unsupported_python_is_an_error(self):
        with mock.patch.object(doctor.sys, "version_info", (3, 11)):
            result = self.diagnose_with()
        checks = {item["name"]: item for item in result["checks"]}
        self.assertFalse(result["ok"])
        self.assertEqual(checks["Python"]["status"], "error")

    def test_output_does_not_expose_home_or_probe_errors(self):
        with mock.patch.dict(os.environ, {"VOX_HOME": "/private/example-user/vox"}):
            result = self.diagnose_with(
                dependencies={}, native=False, storage=(False, None)
            )
        output = json.dumps(result)
        self.assertNotIn("/private/example-user", output)

    def test_crashed_dependency_probe_does_not_report_success(self):
        result = self.diagnose_with(dependencies={})
        checks = {item["name"]: item for item in result["checks"]}
        self.assertFalse(result["ok"])
        for name in doctor._DEPENDENCIES:
            self.assertEqual(checks[name]["status"], "error")

    def test_native_and_metal_are_executed_in_children(self):
        with mock.patch.object(doctor, "_child", return_value=None) as child:
            self.assertFalse(doctor._metal())
            self.assertIn("mlx.core", child.call_args.args[0])

    def test_child_crash_timeout_and_bad_output_are_safe(self):
        cases = [
            subprocess.CompletedProcess([], -6, "", ""),
            subprocess.CompletedProcess([], 0, "not json", ""),
            subprocess.TimeoutExpired("probe", 30),
            OSError("private path"),
        ]
        for case in cases:
            with (
                self.subTest(case=type(case).__name__),
                mock.patch.object(doctor.subprocess, "run") as run,
            ):
                if isinstance(case, Exception):
                    run.side_effect = case
                else:
                    run.return_value = case
                self.assertIsNone(doctor._child("probe"))

    def test_native_uses_packaged_library_and_requires_probe_success(self):
        with tempfile.TemporaryDirectory() as directory:
            package = Path(directory)
            with (
                mock.patch.object(
                    doctor.runtime,
                    "NATIVE",
                    package / "lib" / doctor.runtime.NATIVE.name,
                ),
                mock.patch.object(doctor, "_child", return_value=True) as child,
            ):
                self.assertFalse(doctor._native())
                child.assert_not_called()
                (package / "lib").mkdir()
                library = doctor.runtime.NATIVE
                library.touch()
                self.assertTrue(doctor._native())
                self.assertEqual(
                    child.call_args.args[1:], (str(library), *doctor._SYMBOLS)
                )
                child.return_value = None
                self.assertFalse(doctor._native())

    def test_storage_checks_nearest_existing_parent_without_creating_home(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "missing" / "vox"
            with mock.patch.dict(os.environ, {"VOX_HOME": str(root)}):
                writable, free = doctor._storage()
            self.assertTrue(writable)
            self.assertIsNotNone(free)
            self.assertFalse(root.exists())
            self.assertFalse(root.parent.exists())

    def test_storage_file_and_inaccessible_parent_fail(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "file"
            root.touch()
            with mock.patch.dict(os.environ, {"VOX_HOME": str(root)}):
                self.assertEqual(doctor._storage(), (False, None))
            with (
                mock.patch.dict(os.environ, {"VOX_HOME": str(Path(directory) / "new")}),
                mock.patch.object(doctor.os, "access", return_value=False),
            ):
                writable, _ = doctor._storage()
                self.assertFalse(writable)


if __name__ == "__main__":
    unittest.main()
