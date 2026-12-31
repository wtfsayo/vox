import contextlib
import io
import json
import os
import shlex
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from vox import cli, languages


class CliEdgeTests(unittest.TestCase):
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
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = cli.main(list(args))
        return code, stdout.getvalue(), stderr.getvalue()

    def test_offline_missing_model_has_machine_readable_recovery(self):
        code, out, err = self.invoke(
            "fetch", "--language", "Hinglish", "--offline", "--json"
        )
        self.assertNotEqual(code, 0)
        self.assertEqual(out, "")
        error = json.loads(err)
        self.assertEqual(error["reason"], "missing_model")
        recovery = error["next"][0]
        self.assertEqual(
            recovery["argv"], ["vox", "fetch", "-l", "hi", "-m", "tinyasr"]
        )
        self.assertEqual(shlex.split(recovery["command"]), recovery["argv"])
        self.assertFalse((self.root / "home").exists())

    def test_invalid_options_and_fields_fail_before_model_work(self):
        cases = [
            ("fetch", "-l", "en", "--language", "hi", "--json"),
            ("fetch", "--languag", "en", "--json"),
            ("languages", "--language", "en", "--json"),
            ("languages", "--mode", "unknown", "--json"),
            ("fetch", "--mode", "fast", "--model", "parakeet", "--json"),
            ("fetch", "--mode", "fast", "--mode", "quality", "--json"),
            ("fetch", "--ranked", "--json"),
            ("fetch", "--json", "--fields", "engine,engne"),
            ("fetch", "--json", "--fields", "engine,engine"),
            ("fetch", "--fields", "engine"),
        ]
        with mock.patch.object(cli.cache, "ensure") as ensure:
            for args in cases:
                with self.subTest(args=args):
                    code, out, err = self.invoke(*args)
                    self.assertNotEqual(code, 0)
                    self.assertEqual(out, "")
                    if "--json" in args:
                        self.assertEqual(json.loads(err)["reason"], "invalid_input")
                    else:
                        self.assertTrue(err)
        ensure.assert_not_called()

    def test_media_dry_run_does_not_write_output_or_models(self):
        source = self.root / "recording.wav"
        source.write_bytes(b"media")
        output = self.root / "result.txt"
        with (
            mock.patch.object(cli, "validate_media") as validate,
            mock.patch.object(cli.cache, "ensure") as ensure,
        ):
            code, out, err = self.invoke(
                "transcribe",
                str(source),
                "--output",
                str(output),
                "--dry-run",
                "--json",
            )
        self.assertEqual(code, 0, err)
        self.assertEqual(json.loads(out)["outcome"], "planned")
        validate.assert_called_once_with(source)
        ensure.assert_not_called()
        self.assertFalse(output.exists())
        self.assertFalse((self.root / "home").exists())
        self.assertEqual(source.read_bytes(), b"media")

    def test_existing_output_is_not_clobbered(self):
        source = self.root / "recording.wav"
        source.write_bytes(b"media")
        output = self.root / "result.txt"
        output.write_text("keep me", encoding="utf-8")
        with (
            mock.patch.object(cli, "validate_media") as validate,
            mock.patch.object(cli.cache, "ensure") as ensure,
        ):
            code, out, err = self.invoke(
                "transcribe", str(source), "--output", str(output), "--json"
            )
        self.assertNotEqual(code, 0)
        self.assertEqual(out, "")
        self.assertEqual(json.loads(err)["reason"], "invalid_input")
        self.assertEqual(output.read_text(encoding="utf-8"), "keep me")
        validate.assert_not_called()
        ensure.assert_not_called()

    def test_language_aliases_and_conflicts(self):
        self.assertEqual(languages.resolve("  HINGLISH ").code, "hi")
        self.assertEqual(languages.resolve("jw", "whisper").code, "jv")
        self.assertEqual(languages.resolve("jw", "whisper").token, "jw")
        for language, model in [("hi", "parakeet"), ("auto", "tinyasr")]:
            with self.subTest(language=language, model=model):
                code, out, err = self.invoke(
                    "fetch", "--language", language, "--model", model, "--json"
                )
                self.assertNotEqual(code, 0)
                self.assertEqual(out, "")
                self.assertEqual(json.loads(err)["reason"], "invalid_input")

    def test_mlx_only_models_match_platform_in_help_and_cache(self):
        code, help_text, err = self.invoke("help", "fetch")
        self.assertEqual(code, 0, err)
        code, out, err = self.invoke("models", "--json")
        self.assertEqual(code, 0, err)
        models = {row["model"] for row in json.loads(out)["models"]}
        for engine in ("whisper-tiny", "qwen", "nano", "ultra"):
            with self.subTest(engine=engine):
                self.assertEqual(engine in models, languages.MLX)
                self.assertEqual(engine in help_text, languages.MLX)
                if not languages.MLX:
                    for language in ("en", "auto"):
                        with self.assertRaisesRegex(ValueError, "unknown model"):
                            languages.resolve(language, engine)

    @unittest.skipUnless(languages.MLX, "Apple Silicon only")
    def test_nano_and_ultra_strict_languages(self):
        nano = {
            "ar",
            "de",
            "el",
            "en",
            "es",
            "fr",
            "it",
            "ja",
            "ko",
            "nl",
            "pl",
            "pt",
            "vi",
            "zh",
        }
        ultra = {
            "bg",
            "cs",
            "da",
            "de",
            "el",
            "en",
            "es",
            "et",
            "fi",
            "fr",
            "hr",
            "hu",
            "it",
            "lt",
            "lv",
            "mt",
            "nl",
            "pl",
            "pt",
            "ro",
            "ru",
            "sk",
            "sl",
            "sv",
            "uk",
        }
        for engine, supported in (("nano", nano), ("ultra", ultra)):
            for row in languages.languages():
                language = row["code"]
                with self.subTest(engine=engine, language=language):
                    if language not in supported:
                        with self.assertRaisesRegex(ValueError, "does not support"):
                            languages.resolve(language, engine)
                        continue
                    route = languages.resolve(language, engine)
                    self.assertEqual(route.engine, engine)
                    self.assertEqual(
                        route.token, language if engine == "nano" else None
                    )
            code, out, err = self.invoke(
                "fetch", "-l", "auto", "-m", engine, "--dry-run", "--json"
            )
            self.assertEqual(code, 0, err)
            self.assertEqual(json.loads(out)["model"]["model"], engine)
        self.assertEqual(languages.resolve("auto", "nano").token, "auto")
        self.assertIsNone(languages.resolve("auto", "ultra").token)

    def test_ranked_modes_plan_every_language_without_downloads(self):
        for mode in ("fast", "quality"):
            code, out, err = self.invoke(
                "languages", "--ranked", "--mode", mode, "--json"
            )
            self.assertEqual(code, 0, err)
            rows = json.loads(out)["languages"]
            self.assertEqual([r["rank"] for r in rows], list(range(1, 71)))
            self.assertEqual(len({r["iso3"] for r in rows}), 70)
            for row in rows:
                with self.subTest(mode=mode, language=row["name"]):
                    code, out, err = self.invoke(
                        "fetch",
                        "-l",
                        row["iso3"],
                        "--mode",
                        mode,
                        "--dry-run",
                        "--json",
                    )
                    self.assertEqual(code, 0, err)
                    plan = json.loads(out)
                    self.assertEqual(plan["language"], row["code"])
                    self.assertEqual(plan["engine"], row["engine"])
                    self.assertEqual(plan["model"]["pack"], row["pack"])
                    self.assertGreater(plan["model"]["downloadBytes"], 0)
        self.assertFalse((self.root / "home").exists())

    def test_mode_preferences_and_fallbacks(self):
        for language, fast, quality in [
            ("English", "tinyasr", languages.MODES["quality"]),
            ("Spanish", "tinyasr", languages.MODES["quality"]),
            ("Japanese", "tinyasr", "tinyasr"),
            ("Swahili", "omni", "omni"),
            (
                "Wu Chinese",
                "qwen" if languages.MLX else "whisper",
                "qwen" if languages.MLX else "whisper",
            ),
            ("Tagalog", "whisper", "whisper"),
            ("auto", "whisper", "whisper"),
        ]:
            for mode, engine in [("fast", fast), ("quality", quality)]:
                with self.subTest(language=language, mode=mode):
                    route = languages.resolve(language, mode=mode)
                    self.assertEqual(route.engine, engine)
                    if engine != languages.MODES[mode]:
                        self.assertTrue(route.note)
        self.assertEqual(languages.resolve("Spanish").engine, "tinyasr")
        self.assertIn("Hakka recognition", languages.resolve("hak", mode="fast").note)

    def test_offline_recovery_fetches_the_selected_engine(self):
        code, out, err = self.invoke(
            "fetch", "-l", "French", "--mode", "quality", "--offline", "--json"
        )
        self.assertEqual((code, out), (1, ""))
        self.assertEqual(
            json.loads(err)["next"][0]["argv"],
            ["vox", "fetch", "-l", "fr", "-m", languages.MODES["quality"]],
        )

    def test_ranked_dialects_remain_distinct(self):
        rows = {row["code"]: row for row in languages.languages()}
        for code in ("zh", "yue", "wuu", "ar", "arz"):
            with self.subTest(code=code):
                self.assertIsNotNone(rows[code]["rank"])
                self.assertEqual(languages.resolve(code).code, code)
        self.assertEqual(languages.resolve("Cantonese").code, "yue")
        self.assertNotEqual(rows["zh"]["iso3"], rows["yue"]["iso3"])
        route = languages.resolve("wuu")
        if not languages.MLX:
            self.assertEqual(route.token, "zh")
        self.assertEqual(route.code, "wuu")
        self.assertIsNotNone(route.note)


if __name__ == "__main__":
    unittest.main()
