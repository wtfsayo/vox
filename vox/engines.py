import os
import subprocess
import tempfile
from pathlib import Path

from . import runtime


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


def _cpu_windows(source: Path):
    import numpy as np

    # Parakeet prefers 15–20 s utterances. Whisper truncates at 29.5 s.
    # Cut at the center of the quietest 100 ms, carrying the rest forward.
    start, limit, frame = 15 * 16000, 20 * 16000, 1600
    pending = None
    for data in audio_chunks(source, seconds=20):
        samples = np.frombuffer(data, dtype="<f4")
        if pending is not None:
            samples = np.concatenate((pending, samples))
        while samples.size > limit:
            frames = samples[start:limit].reshape(-1, frame)
            energy = np.einsum("ij,ij->i", frames, frames)
            cut = start + energy.argmin() * frame + frame // 2
            yield samples[:cut]
            samples = samples[cut:]
        pending = samples
    if pending is not None:
        yield pending


def _transcribe_cpu(source: Path, route, path: Path) -> str:
    from sherpa_onnx import OfflineRecognizer

    if route.engine == "parakeet":
        recognizer = OfflineRecognizer.from_transducer(
            encoder=str(path / "encoder.int8.onnx"),
            decoder=str(path / "decoder.int8.onnx"),
            joiner=str(path / "joiner.int8.onnx"),
            tokens=str(path / "tokens.txt"),
            model_type="nemo_transducer",
            num_threads=4,
        )
    else:
        recognizer = OfflineRecognizer.from_whisper(
            encoder=str(path / "base-encoder.int8.onnx"),
            decoder=str(path / "base-decoder.int8.onnx"),
            tokens=str(path / "base-tokens.txt"),
            language=route.token or "",
            task="transcribe",
            num_threads=4,
        )

    parts = []
    for samples in _cpu_windows(source):
        if not samples.any():
            continue
        stream = recognizer.create_stream()
        stream.accept_waveform(16000, samples)
        recognizer.decode_stream(stream)
        if text := stream.result.text.strip():
            parts.append(text)
    return " ".join(parts)


def transcribe(source: Path, route, path: Path) -> str:
    os.environ["HF_HUB_OFFLINE"] = "1"
    try:
        if route.engine == "tinyasr":
            from .tinyasr import transcribe as run

            return run(source, path, route.token, route.pack)
        if route.engine == "omni":
            from .omni import transcribe as run

            return run(source, path)
        if not runtime.MLX and route.engine in ("parakeet", "whisper"):
            return _transcribe_cpu(source, route, path)
        if route.engine in ("parakeet", "ultra"):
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
        if route.engine not in ("qwen", "nano", "whisper-cpu"):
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
            if route.engine in ("qwen", "nano"):
                from mlx_audio.stt import load

                model = load(str(path))
                if route.engine == "nano":
                    result = model.generate(
                        str(wav),
                        language=route.token,
                        transcript_mode="clean",
                        word_timestamps=False,
                    )
                else:
                    result = model.generate(str(wav), language=route.token)
                return result.text.strip()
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
