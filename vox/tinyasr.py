import ctypes as c
import json
import os
from pathlib import Path

from .engines import audio_chunks


def transcribe(source: Path, models: Path, language: str, pack: str) -> str:
    lib = c.CDLL(str(Path(__file__).with_name("lib") / "libtinyasr.dylib"))
    ptr, string, size, uint = c.c_void_p, c.c_char_p, c.c_size_t, c.c_uint32

    def bind(name, result, *args):
        fn = getattr(lib, "tinyasr_" + name)
        fn.restype, fn.argtypes = result, args
        return fn

    load = bind("load_file", ptr, string, string, string, size)
    paragraph = bind("set_para_file", c.c_int, ptr, string, string, size)
    threads = bind("set_threads", None, ptr, uint)
    new = bind("file_new", ptr, ptr, string, uint, string, size)
    push = bind("file_push", None, ptr, ptr, size)
    take = bind("file_next", string, ptr)
    finish = bind("file_finish", None, ptr)
    close = bind("file_free", None, ptr)
    free = bind("free", None, ptr)
    err = c.create_string_buffer(512)
    model = load(
        os.fsencode(models / (pack + ".tzf")),
        os.fsencode(models / "silero_vad.onnx"),
        err,
        len(err),
    )
    if not model:
        raise RuntimeError(err.value.decode("utf-8", "replace"))
    session = None
    parts = []

    def drain():
        while chunk := take(session):
            for word in json.loads(chunk):
                if not word.get("join"):
                    parts.append(" ")
                parts.append(word["text"])

    try:
        if not paragraph(model, os.fsencode(models / "tinypar.tpar"), err, len(err)):
            raise RuntimeError(err.value.decode("utf-8", "replace"))
        threads(model, 4)
        session = new(model, language.encode(), 4, err, len(err))
        if not session:
            raise RuntimeError(err.value.decode("utf-8", "replace"))
        for pcm in audio_chunks(source, seconds=1):
            samples = (c.c_float * (len(pcm) // c.sizeof(c.c_float))).from_buffer_copy(
                pcm
            )
            push(session, samples, len(samples))
            drain()
        finish(session)
        drain()
        return "".join(parts).strip()
    finally:
        close(session)
        free(model)
