import contextlib
import io
import json
import os
import subprocess
import tempfile
import unittest
import wave
from array import array
from pathlib import Path
from unittest import mock

from vox import cli, recording


class RecordEdgeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        env = mock.patch.dict(os.environ, {"VOX_HOME": str(self.root / "home")})
        env.start()
        self.addCleanup(env.stop)
        for name, result in (
            ("vox.doctor._metal", True),
            ("vox.selection._pressure", False),
        ):
            patch = mock.patch(name, return_value=result)
            patch.start()
            self.addCleanup(patch.stop)

    def invoke(self, *args):
        stdout, stderr = io.StringIO(), io.StringIO()
        with (
            mock.patch("sys.stdin", io.StringIO()),
            contextlib.redirect_stdout(stdout),
            contextlib.redirect_stderr(stderr),
            mock.patch(
                "subprocess.Popen", side_effect=AssertionError("unexpected subprocess")
            ) as launch,
            mock.patch(
                "socket.create_connection",
                side_effect=AssertionError("unexpected network"),
            ) as connect,
        ):
            code = cli.main(list(args))
        launch.assert_not_called()
        connect.assert_not_called()
        return code, stdout.getvalue(), stderr.getvalue()

    def test_noninteractive_recording_requires_duration(self):
        for args in ((), ("record",), ("record", "--source", "mic")):
            with self.subTest(args=args):
                code, out, err = self.invoke(*args)
                self.assertEqual(code, 2)
                self.assertEqual(out, "")
                self.assertTrue(err)

    def test_dry_run_without_duration_plans_both_sources(self):
        with mock.patch.object(cli.cache, "ensure") as ensure:
            code, out, err = self.invoke("record", "--dry-run", "--json")
        self.assertEqual(code, 0, err)
        plan = json.loads(out)
        self.assertEqual(plan["outcome"], "planned")
        self.assertEqual(plan["source"], "both")
        ensure.assert_not_called()
        self.assertFalse((self.root / "home").exists())

    def test_fractional_duration_and_language_routing(self):
        for source in ("mic", "system", "both"):
            with self.subTest(source=source):
                code, out, err = self.invoke(
                    "record",
                    "--source",
                    source,
                    "--duration",
                    "0.1",
                    "--mode",
                    "fast",
                    "-l",
                    "es",
                    "--dry-run",
                    "--json",
                )
                self.assertEqual(code, 0, err)
                plan = json.loads(out)
                self.assertEqual(plan["source"], source)
                self.assertEqual(plan["engine"], "tinyasr")
                self.assertEqual(plan["language"], "es")

    def test_invalid_arguments_fail_before_model_or_capture(self):
        cases = [
            ("record", "--source", "speaker", "--duration", "1"),
            ("record", "extra", "--duration", "1"),
            ("fetch", "--source", "mic", "--dry-run"),
            ("fetch", "--duration", "1", "--dry-run"),
        ]
        for duration in ("0", "-0.1", "nan", "inf", "1e999", "abc"):
            cases.append(("record", "--duration", duration))
        with mock.patch.object(cli.cache, "ensure") as ensure:
            for args in cases:
                with self.subTest(args=args):
                    code, out, err = self.invoke(*args, "--json")
                    self.assertEqual(code, 2)
                    self.assertEqual(out, "")
                    self.assertEqual(json.loads(err)["reason"], "invalid_input")
        ensure.assert_not_called()

    def test_existing_output_is_not_clobbered(self):
        output = self.root / "result.txt"
        output.write_text("keep me", encoding="utf-8")
        with mock.patch.object(cli.cache, "ensure") as ensure:
            code, out, err = self.invoke(
                "record", "--duration", "1", "-o", str(output), "--json"
            )
        self.assertEqual(code, 2)
        self.assertEqual(out, "")
        self.assertEqual(json.loads(err)["reason"], "invalid_input")
        self.assertEqual(output.read_text(encoding="utf-8"), "keep me")
        ensure.assert_not_called()

    def test_mixed_recording_preserves_both_sources_and_start_offset(self):
        for name, level in [("mic", 0.25), ("system", -0.25)]:
            subprocess.run(
                [
                    "ffmpeg",
                    "-nostdin",
                    "-v",
                    "error",
                    "-f",
                    "lavfi",
                    "-i",
                    f"aevalsrc={level}:s=48000:d=0.1",
                    "-c:a",
                    "pcm_s16le",
                    str(self.root / f"{name}.caf"),
                ],
                check=True,
            )
        (self.root / "offsets.json").write_text('{"mic":0.0,"system":0.2}')
        path, warning = recording._mix(self.root, "both")
        self.assertIsNone(warning)
        with wave.open(str(path)) as audio:
            self.assertEqual((audio.getnchannels(), audio.getframerate()), (1, 16000))
            samples = array("h", audio.readframes(audio.getnframes()))
        self.assertGreater(samples[800], 2000)
        self.assertEqual(samples[2400], 0)
        self.assertLess(samples[4000], -2000)

    def test_mix_failure_keeps_the_other_track(self):
        track = self.root / "mic.caf"
        track.write_bytes(b"damaged track")
        (self.root / "offsets.json").write_text('{"mic":0,"system":0}')
        with self.assertRaises(RuntimeError):
            recording._mix(self.root, "both")
        self.assertEqual(track.read_bytes(), b"damaged track")
        self.assertFalse((self.root / "meeting.wav").exists())

    def test_failed_transcription_can_retry_the_saved_audio(self):
        audio = self.root / "meeting.wav"
        audio.touch()
        with (
            mock.patch.object(recording, "record", return_value=(audio, None)),
            mock.patch.object(
                cli.cache, "ensure", side_effect=RuntimeError("download stopped")
            ),
        ):
            code, out, err = self.invoke(
                "record", "--duration", "1", "-l", "es", "--mode", "fast", "--json"
            )
        self.assertEqual((code, out), (1, ""))
        failure = json.loads(err)
        self.assertEqual(failure["data"]["recording"], str(audio))
        self.assertEqual(
            failure["next"][0]["argv"],
            ["vox", "transcribe", str(audio), "-l", "es", "-m", "tinyasr"],
        )
        self.assertTrue(audio.exists())

    def test_offline_missing_model_fails_before_capture(self):
        code, out, err = self.invoke("record", "--offline", "--json", "--duration", "1")
        self.assertEqual(code, 1)
        self.assertEqual(out, "")
        self.assertEqual(json.loads(err)["reason"], "missing_model")


if __name__ == "__main__":
    unittest.main()
