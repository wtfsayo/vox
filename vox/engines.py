import os
import subprocess
import tempfile
from pathlib import Path


def audio_chunks(source: Path, seconds: int = 30):
    """Decode arbitrary media to bounded, 16 kHz mono float PCM chunks."""
    command = [
        "ffmpeg",
        "-nostdin",
        "-v",
        "error",
        "-i",
        str(source),
        "-vn",
        "-ac",
        "1",
        "-ar",
        "16000",
        "-f",
        "f32le",
        "pipe:1",
    ]
    with (
        tempfile.TemporaryFile() as errors,
        subprocess.Popen(command, stdout=subprocess.PIPE, stderr=errors) as process,
    ):
        try:
            while data := process.stdout.read(seconds * 16000 * 4):
                yield data
            if process.wait():
                errors.seek(0)
                raise RuntimeError(
                    errors.read().decode("utf-8", "replace").strip() or "ffmpeg failed"
                )
        finally:
            process.stdout.close()
            if process.poll() is None:
                process.terminate()
                process.wait()


def transcribe(source: Path, route, path: Path) -> str:
    os.environ["HF_HUB_OFFLINE"] = "1"
    try:
        if route.engine == "tinyasr":
            from .tinyasr import transcribe as run

            return run(source, path, route.token, route.pack)
        if route.engine == "omni":
            from .omni import transcribe as run

            return run(source, path)
        if route.engine == "parakeet":
            from parakeet_mlx import from_pretrained

            model = from_pretrained(str(path))
            return model.transcribe(str(source), chunk_duration=120).text.strip()
        if route.engine in ("whisper", "whisper-tiny"):
            import mlx_whisper

            return mlx_whisper.transcribe(
                str(source),
                path_or_hf_repo=str(path),
                language=route.token,
                verbose=False,
            )["text"].strip()
        if route.engine not in ("qwen", "whisper-cpu"):
            raise ValueError(f"Unknown engine: {route.engine}")

        with tempfile.TemporaryDirectory() as directory:
            wav = Path(directory) / "audio.wav"
            result = subprocess.run(
                [
                    "ffmpeg",
                    "-nostdin",
                    "-v",
                    "error",
                    "-i",
                    str(source),
                    "-vn",
                    "-ac",
                    "1",
                    "-ar",
                    "16000",
                    "-c:a",
                    "pcm_s16le",
                    str(wav),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            if result.returncode:
                raise RuntimeError(result.stderr.strip() or "ffmpeg failed")
            if route.engine == "qwen":
                from mlx_audio.stt import load

                model = load(str(path))
                return model.generate(str(wav), language=route.token).text.strip()
            result = subprocess.run(
                [
                    "whisper-cli",
                    "-m",
                    str(path),
                    "-ng",
                    "-np",
                    "-nt",
                    "-t",
                    "4",
                    "-bs",
                    "1",
                    "-bo",
                    "1",
                    "-l",
                    route.token,
                    "-f",
                    str(wav),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            if result.returncode:
                raise RuntimeError(result.stderr.strip() or "whisper-cli failed")
            return result.stdout.strip()
    except (ValueError, OSError) as exc:
        raise RuntimeError(f"Transcription failed: {exc}") from None
