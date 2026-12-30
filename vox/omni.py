import os
import unicodedata
from pathlib import Path

from .engines import audio_chunks


def transcribe(source: Path, path: Path) -> str:
    os.environ["HF_HUB_OFFLINE"] = "1"
    import numpy as np
    import onnxruntime as ort

    tokens = {}
    with (path / "tokens.txt").open(encoding="utf-8") as stream:
        for line in stream:
            fields = line.split()
            if len(fields) == 1:
                tokens[int(fields[0])] = " "
            elif len(fields) == 2:
                tokens[int(fields[1])] = (
                    fields[0].replace("▁", " ", 1)
                    if fields[0].startswith("▁")
                    else fields[0]
                )

    options = ort.SessionOptions()
    options.intra_op_num_threads = 4
    options.inter_op_num_threads = 1
    options.log_severity_level = 3
    session = ort.InferenceSession(
        str(path / "model.int8.onnx"),
        sess_options=options,
        providers=["CPUExecutionProvider"],
    )
    input_name = session.get_inputs()[0].name
    parts = []
    for pcm in audio_chunks(source, seconds=15):
        samples = np.frombuffer(pcm, dtype="<f4").copy()
        if len(samples) < 400:
            samples = np.pad(samples, (0, 400 - len(samples)))
        samples -= samples.mean()
        samples *= np.float32(1.0 / np.sqrt(np.mean(samples * samples) + 1e-5))
        logits = session.run(None, {input_name: samples.reshape(1, -1)})[0]
        ids = logits[0].argmax(axis=-1)
        previous = 0
        chars = []
        for value in ids:
            index = int(value)
            if index != previous and index != 0:
                chars.append(tokens[index])
            previous = index
        text = "".join(chars).strip()
        if text:
            if parts and _word_char(parts[-1][-1]) and _word_char(text[0]):
                parts.append(" ")
            parts.append(text)
    return "".join(parts)


def _word_char(char: str) -> bool:
    return (char.isalnum() or unicodedata.category(char).startswith("M")) and (
        unicodedata.east_asian_width(char) not in ("W", "F")
    )
