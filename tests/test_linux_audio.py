import contextlib
import io
import os
import subprocess
import tempfile
import unittest
import wave
from array import array
from pathlib import Path
from unittest import mock

from vox import linux_audio, recording

INFO = "Default Sink: speakers\nDefault Source: headset\n"
SOURCES = """Source #1
    Name: headset
    Monitor of Sink: n/a
Source #2
    Name: playback
    Monitor of Sink: speakers
Source #3
    Name: other.monitor
    Monitor of Sink: other
"""


class LinuxAudioTests(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        stack.enter_context(mock.patch.dict(os.environ, {"VOX_HOME": str(self.root)}))
        stack.enter_context(mock.patch.object(recording, "LINUX", True))
        self.which = stack.enter_context(mock.patch("shutil.which", return_value=True))
        self.pactl = stack.enter_context(mock.patch.object(linux_audio, "_pactl"))
        self.pactl.side_effect = self.query
        self.real_stream = linux_audio._stream
        self.stream = stack.enter_context(mock.patch.object(linux_audio, "_stream"))
        self.select = stack.enter_context(
            mock.patch.object(linux_audio, "select")
        ).select
        self.clock = stack.enter_context(
            mock.patch.object(linux_audio, "monotonic", return_value=0)
        )

    def query(self, *args):
        return {("info",): INFO, ("list", "sources"): SOURCES}[args]

    def test_permissions_exclude_monitors_as_inputs_and_unrelated_sinks(self):
        self.assertEqual(recording.permissions(), {"input": True, "system": True})
        self.pactl.side_effect = [
            "Default Sink: absent\nDefault Source: playback",
            SOURCES,
        ]
        self.assertEqual(recording.permissions(), {"input": False, "system": False})
        self.stream.assert_not_called()

    def test_missing_tools_and_denied_server(self):
        self.which.side_effect = lambda name: name != "parec"
        self.assertIsNone(recording.permissions())
        with self.assertRaisesRegex(RuntimeError, "parec"):
            recording.record("mic", 1, False)
        self.which.side_effect = None
        self.pactl.side_effect = RuntimeError("Access denied")
        self.assertEqual(recording.permissions(), {"input": False, "system": False})
        with self.assertRaisesRegex(RuntimeError, "Access denied"):
            recording.record("system", 1, False)
        self.stream.assert_not_called()

    def test_both_requires_monitor_before_opening_microphone(self):
        self.pactl.side_effect = [INFO, SOURCES.replace("speakers", "unrelated")]
        with self.assertRaisesRegex(RuntimeError, "No monitor"):
            recording.record("both", 1, False)
        self.stream.assert_not_called()

    def test_interactive_mix_preserves_delayed_monitor_and_stops_on_enter(self):
        mic = io.BytesIO(b"\x00\x20" * 1600)
        system = io.BytesIO(b"\x00\xe0" * 1600)
        pipes = {"headset": mic, "playback": system}
        self.stream.side_effect = lambda device: contextlib.nullcontext(
            (pipes[device], io.BytesIO())
        )
        stdin = io.StringIO("\nnext\n")
        stderr = io.StringIO()

        def packets(readers, *_):
            if mic.tell() == 0:
                return [mic], [], []
            if system.tell() == 0:
                self.clock.return_value = 0.2
                return [system], [], []
            self.assertIn(stdin, readers)
            return [stdin], [], []

        self.select.side_effect = packets
        with mock.patch("sys.stdin", stdin), contextlib.redirect_stderr(stderr):
            path, warning = recording.record("both", None, True)
        self.assertIsNone(warning)
        self.assertIn("Press Enter", stderr.getvalue())
        self.assertEqual(stdin.read(), "next\n")
        self.assertEqual(list(path.parent.iterdir()), [path])
        with wave.open(str(path)) as audio:
            self.assertEqual((audio.getnchannels(), audio.getframerate()), (1, 16000))
            samples = array("h", audio.readframes(audio.getnframes()))
        self.assertGreater(samples[800], 2000)
        self.assertEqual(samples[2400], 0)
        self.assertLess(samples[4000], -2000)

    def test_duration_starts_after_first_packet_and_silent_monitor_warns(self):
        mic = io.BytesIO(b"\x00\x20" * 1600)
        monitor = io.BytesIO(bytes(3200))
        self.stream.side_effect = [
            contextlib.nullcontext((pipe, io.BytesIO())) for pipe in (mic, monitor)
        ]

        def packets(*_):
            if mic.tell() == 0:
                self.clock.return_value = 2
                return [mic, monitor], [], []
            return [], [], []

        self.select.side_effect = packets
        path, warning = recording.record("both", 0.1, False)
        self.assertAlmostEqual(self.select.call_args.args[-1], 0.1)
        self.assertIn("System audio was silent", warning)
        self.assertTrue(path.exists())

    def test_single_source_saves_only_requested_audio(self):
        for source, device in (("mic", "headset"), ("system", "playback")):
            with self.subTest(source=source):
                pipe = io.BytesIO(b"\x00\x20" * 1600)
                self.stream.return_value = contextlib.nullcontext((pipe, io.BytesIO()))
                self.select.side_effect = [([pipe], [], []), ([], [], [])]
                path, warning = recording.record(source, 0.1, False)
                self.assertIsNone(warning)
                self.stream.assert_called_once_with(device)
                self.stream.reset_mock()
                with wave.open(str(path)) as audio:
                    self.assertEqual(audio.readframes(1600), pipe.getvalue())

    def test_missing_first_packet_fails_instead_of_hanging(self):
        self.stream.return_value = contextlib.nullcontext((io.BytesIO(), io.BytesIO()))
        self.select.return_value = ([], [], [])
        with self.assertRaisesRegex(RuntimeError, "No audio data"):
            recording.record("mic", None, True)
        self.assertGreater(self.select.call_args.args[-1], 0)

    def test_silent_system_only_is_not_transcribed(self):
        pipe = io.BytesIO(bytes(3200))
        self.stream.return_value = contextlib.nullcontext((pipe, io.BytesIO()))
        self.select.side_effect = [([pipe], [], []), ([], [], [])]
        with self.assertRaisesRegex(RuntimeError, "System audio was silent"):
            recording.record("system", 0.1, False)

    def test_stream_error_preserves_partial_audio(self):
        pipe = io.BytesIO(b"\x00\x20" * 1600)
        self.stream.return_value = contextlib.nullcontext(
            (pipe, io.BytesIO(b"Access denied"))
        )
        self.select.return_value = ([pipe], [], [])
        with self.assertRaisesRegex(RuntimeError, "Access denied.*partial audio"):
            recording.record("mic", 30, False)
        self.assertEqual(
            next(self.root.rglob("mic.s16le")).read_bytes(), pipe.getvalue()
        )

    def test_interruption_terminates_both_processes_even_if_one_hangs(self):
        self.stream.side_effect = self.real_stream
        children = [mock.MagicMock(), mock.MagicMock()]
        for child in children:
            child.__enter__.return_value = child
        children[1].wait.side_effect = subprocess.TimeoutExpired("parec", 2)
        self.select.side_effect = KeyboardInterrupt
        with (
            mock.patch("subprocess.Popen", side_effect=children),
            self.assertRaises(KeyboardInterrupt),
        ):
            recording.record("both", None, True)
        for child in children:
            child.terminate.assert_called_once()
        children[1].kill.assert_called_once()
