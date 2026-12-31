"""macOS: python -m benchmarks.switching OUTPUT_DIR [--offline]

Generate local synthetic speech with say and FFmpeg. Replay identical 16 kHz
float PCM through one native session per row. This probes fixed language tokens,
not an automatic mode. No microphone input or existing recordings are used.
"""

import argparse
import ctypes as c
import json
import os
import platform
import resource
import sqlite3
import subprocess
import sys
import tempfile
import time
import unicodedata
from contextlib import contextmanager
from datetime import UTC, datetime
from pathlib import Path
from types import SimpleNamespace

from benchmarks.bench import chip_name, digest, normalize, positive_integer
from vox import cache, runtime

RATE = 16000
VOICES = {
    'en': 'Samantha', 'es': 'Paulina', 'ru': 'Milena', 'uk': 'Lesya',
    'fr': 'Jacques', 'de': 'Anna', 'hi': 'Lekha',
}
CASES = {
    'en-es-en': (('en-es-it-pt',), [
        'Please bring me a glass of water', 'y un poco de pan con queso',
        'before we leave for the airport',
    ]),
    'en-ru-uk': (('en-ru-uk',), [
        'Tomorrow we will meet at the station', 'а потом мы поедем в город',
        'щоб купити свіжий хліб і молоко',
    ]),
    'fr-de': (('fr-de',), [
        'Je voudrais acheter un billet pour Paris',
        'und morgen mit dem Zug nach Berlin fahren',
    ]),
    'en-hi': (('en-ru-uk', 'hi-mr-ur'), [
        'Please open the window', 'और मुझे एक गिलास पानी दो',
    ]),
}


def scenarios(folder, isolated):
    for case, (packs, phrases) in CASES.items():
        if not isolated:
            audio, joins = synthesize(folder, case, phrases)
            yield case, packs, phrases, None, audio, joins
            continue
        # say can vary between invocations. Reuse the exact original samples.
        with sqlite3.connect((isolated / 'switching.sqlite').resolve().as_uri() + '?mode=ro',
                             uri=True) as db:
            run, sha, joins = db.execute(
                'SELECT run, pcm_sha256, joins FROM results WHERE scenario=? ORDER BY run DESC LIMIT 1',
                (case,),
            ).fetchone()
        source = isolated / run / f'{case}.f32le'
        if digest(source) != sha:
            raise ValueError(f'PCM checksum mismatch: {source}')
        ends = [*json.loads(joins), source.stat().st_size // 4]
        with source.open('rb') as pcm:
            for i, (token, phrase, end) in enumerate(zip(case.split('-'), phrases, ends, strict=True)):
                pack = packs[-1] if token == 'hi' else packs[0]
                audio = folder / f'{case}-{i}.f32le'
                audio.write_bytes(pcm.read(end * 4 - pcm.tell()))
                yield f'{case}-{i}', (pack,), [phrase], token, audio, []


def synthesize(folder, case, phrases):
    audio = folder / f'{case}.f32le'
    joins = []
    trim = 'silenceremove=start_periods=1:start_threshold=-48dB:start_silence=0.015'
    with tempfile.TemporaryDirectory(dir=folder) as temp, audio.open('wb') as out:
        for i, (language, phrase) in enumerate(zip(case.split('-'), phrases, strict=True)):
            aiff = Path(temp) / f'{i}.aiff'
            subprocess.run(['say', '-v', VOICES[language], '-r', '155', '-o', aiff, phrase], check=True)
            if i:
                joins.append(out.tell() // 4)
            start = out.tell()
            subprocess.run([
                'ffmpeg', '-nostdin', '-loglevel', 'error', '-i', aiff,
                '-af', f'{trim},areverse,{trim},areverse', '-ar', str(RATE),
                '-ac', '1', '-f', 'f32le', '-',
            ], stdout=out, check=True)
            if out.tell() - start < 4 * RATE // 2:
                raise ValueError(f'Insufficient speech from {VOICES[language]}')
    return audio, joins


@contextmanager
def model(folder, pack):
    lib = c.CDLL(str(runtime.NATIVE))
    ptr, string, size, uint = c.c_void_p, c.c_char_p, c.c_size_t, c.c_uint32

    def bind(name, result, *args):
        fn = getattr(lib, 'tinyasr_' + name)
        fn.restype, fn.argtypes = result, args
        return fn

    load = bind('load_file', ptr, string, string, string, size)
    free = bind('free', None, ptr)
    paragraph = bind('set_para_file', c.c_int, ptr, string, string, size)
    threads = bind('set_threads', None, ptr, uint)
    count = bind('lang_count', uint, ptr)
    lang = bind('lang', string, ptr, uint)
    chunk = bind('chunk_ms', uint, ptr)
    err = c.create_string_buffer(512)
    handle = load(os.fsencode(folder / f'{pack}.tzf'), os.fsencode(folder / 'silero_vad.onnx'), err, len(err))
    if not handle:
        raise RuntimeError(err.value.decode())
    try:
        if not paragraph(handle, os.fsencode(folder / 'tinypar.tpar'), err, len(err)):
            raise RuntimeError(err.value.decode())
        threads(handle, 4)
        yield handle, bind, [lang(handle, i).decode() for i in range(count(handle))], chunk(handle)
    finally:
        free(handle)


def cuts(samples, joins, step, mode):
    # Change only push boundaries. Center each splice in a push or end a push
    # exactly there; never add silence, reset native state or skip samples.
    if mode == 'file':
        return [*range(RATE, samples, RATE), samples]
    ends = set(range(step, samples, step))
    for join in joins:
        if mode == 'boundary':
            ends.add(join)
        else:
            left, right = join - step // 2, join + step // 2
            ends = {n for n in ends if not left < n < right}
            ends.update((left, right))
    return [*sorted(ends), samples]


def decode(folder, pack, token, mode, audio, joins):
    pcm = audio.read_bytes()
    samples = c.c_char_p(pcm)
    base = c.cast(samples, c.c_void_p).value
    ptr, string, size, uint = c.c_void_p, c.c_char_p, c.c_size_t, c.c_uint32
    err = c.create_string_buffer(512)
    words = []
    first_ms = first_audio_ms = None
    load_start = time.perf_counter()
    with model(folder, pack) as (handle, bind, _, chunk_ms):
        file = mode == 'file'
        api = 'file' if file else 'session'
        if file:
            new = bind('file_new', ptr, ptr, string, uint, string, size)
            take = bind('file_next', string, ptr)
            session = new(handle, token.encode(), 4, err, len(err))
        else:
            new = bind('session_new', ptr, ptr, string, ptr, uint, c.c_int, string, size)
            session = new(handle, token.encode(), None, 4, 0, err, len(err))
        if not session:
            raise RuntimeError(err.value.decode())
        close = bind(api + '_free', None, ptr)
        try:
            push = bind(api + '_push', None if file else string, ptr, ptr, size)
            finish = bind(api + '_finish', None if file else string, ptr)
            ends = cuts(len(pcm) // 4, joins, chunk_ms * RATE // 1000, mode)
            begin = time.perf_counter()
            start = 0
            for end in [*ends, None]:
                if end is None:
                    events = finish(session)
                else:
                    events = push(session, base + start * 4, end - start)
                    start = end
                if file:
                    while batch := take(session):
                        words.extend(json.loads(batch))
                else:
                    for event in json.loads(events):
                        if event['type'] == 'replace':
                            words = event['words']
                        elif event['type'] == 'commit':
                            words.extend(event['words'])
                if words and first_ms is None:
                    first_ms = (time.perf_counter() - begin) * 1000
                    first_audio_ms = start * 1000 / RATE
            elapsed = (time.perf_counter() - begin) * 1000
        finally:
            close(session)
    text = ''.join(('' if w.get('join') else ' ') + w['text'] for w in words).strip()
    return dict(text=text, words=words, push_ends=ends, chunk_ms=chunk_ms,
                setup_ms=(begin - load_start) * 1000, decode_ms=elapsed,
                first_commit_ms=first_ms, first_commit_audio_ms=first_audio_ms,
                peak_rss_bytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)


def score(phrases, text):
    # Minimum word edits, preferring a diagonal on ties. Track exact matches
    # by reference span, since script alone cannot distinguish e.g. ru and uk.
    spans = [normalize(phrase).split() for phrase in phrases]
    ref = [word for span in spans for word in span]
    hyp = normalize(text).split()
    d = [list(range(len(hyp) + 1))]
    for i, a in enumerate(ref, 1):
        row = [i]
        for j, b in enumerate(hyp, 1):
            row.append(min(d[-1][j - 1] + (a != b), d[-1][j] + 1, row[-1] + 1))
        d.append(row)
    i, j = len(ref), len(hyp)
    edits, matches = [], [0] * i
    while i or j:
        if i and j and d[i][j] == d[i - 1][j - 1] + (ref[i - 1] != hyp[j - 1]):
            i, j = i - 1, j - 1
            if ref[i] == hyp[j]:
                matches[i] = 1
            else:
                edits.append(('sub', i, ref[i], hyp[j]))
        elif i and d[i][j] == d[i - 1][j] + 1:
            i -= 1
            edits.append(('del', i, ref[i], ''))
        else:
            j -= 1
            edits.append(('ins', i, '', hyp[j]))
    hits = []
    for span in spans:
        hits.append(sum(matches[i:i + len(span)]))
        i += len(span)
    scripts = sorted({unicodedata.name(ch).split()[0] for ch in text if ch.isalpha()})
    return dict(wer=len(edits) / len(ref), edits=edits[::-1], hits=hits,
                substitutions=sum(e[0] == 'sub' for e in edits),
                deletions=sum(e[0] == 'del' for e in edits),
                insertions=sum(e[0] == 'ins' for e in edits),
                adjacent_repeats=sum(a == b for a, b in zip(hyp, hyp[1:])), scripts=scripts)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    parser.add_argument('--offline', action='store_true', help='require cached weights')
    parser.add_argument('--runs', type=positive_integer, default=1)
    parser.add_argument('--isolated', type=Path, metavar='PREVIOUS_OUTPUT',
                        help='decode each synthetic span from a prior run alone with its matching token')
    args = parser.parse_args()
    if sys.platform != 'darwin':
        parser.error('macOS say voices and macOS ru_maxrss units required')
    args.output.mkdir(parents=True, exist_ok=True)
    run = datetime.now(UTC).isoformat()
    metadata = dict(chip=chip_name(), os=platform.platform(), python=platform.python_version(),
                    ffmpeg=subprocess.check_output(['ffmpeg', '-version'], text=True).splitlines()[0],
                    native=cache._MANIFEST['native'][0]['url'], native_sha256=digest(runtime.NATIVE),
                    voices=VOICES, command=sys.orig_argv)
    db = sqlite3.connect(args.output / 'switching.sqlite')
    db.execute('''CREATE TABLE IF NOT EXISTS results (
        run TEXT, metadata TEXT, scenario TEXT, reference TEXT, pcm_sha256 TEXT, joins TEXT,
        model_url TEXT, model_sha256 TEXT, pack TEXT, token TEXT, mode TEXT, trial INTEGER,
        text TEXT, words TEXT, push_ends TEXT, chunk_ms INTEGER, setup_ms REAL, decode_ms REAL,
        first_commit_ms REAL, first_commit_audio_ms REAL, peak_rss_bytes INTEGER,
        wer REAL, edits TEXT, hits TEXT, substitutions INTEGER, deletions INTEGER,
        insertions INTEGER, adjacent_repeats INTEGER, scripts TEXT)''')
    recordings = args.output / run
    recordings.mkdir()
    for case, packs, phrases, control, audio, joins in scenarios(recordings, args.isolated):
        sha = digest(audio)
        for pack in packs:
            route = SimpleNamespace(engine='tinyasr', pack=pack)
            folder, _ = cache.ensure(route, offline=args.offline)
            _, assets = cache._assets(route)
            url = next(a['url'] for a in assets if a['name'] == f'{pack}.tzf')
            model_sha = digest(folder / f'{pack}.tzf')
            if control:
                tokens = [control]
                modes = ('isolated', 'file')
            else:
                with model(folder, pack) as (_, _, languages, _):
                    tokens = languages
                modes = ('inside', 'boundary', 'file')
            for trial in range(1, args.runs + 1):
                for mode in modes:
                    for token in tokens:
                        # Fresh interpreter per session: peak RSS never carries over.
                        command = [sys.executable, '-m', 'benchmarks.switching', '--worker',
                                   folder, pack, token, mode, audio, json.dumps(joins)]
                        result = json.loads(subprocess.check_output(command))
                        row = dict(run=run, metadata=metadata, scenario=case, reference=phrases,
                                   pcm_sha256=sha, joins=joins, model_url=url, model_sha256=model_sha,
                                   pack=pack, token=token, mode=mode, trial=trial, **result,
                                   **score(phrases, result['text']))
                        values = [json.dumps(v, ensure_ascii=False) if isinstance(v, (dict, list)) else v
                                  for v in row.values()]
                        with db:
                            fields = ','.join(row)
                            params = ','.join('?' for _ in row)
                            db.execute(f'INSERT INTO results ({fields}) VALUES ({params})', values)
                        print(case, pack, mode, token, row['hits'], row['text'], flush=True)
    db.close()


if __name__ == '__main__':
    if sys.argv[1:2] == ['--worker']:
        folder, pack, token, mode, audio, joins = sys.argv[2:]
        print(json.dumps(decode(Path(folder), pack, token, mode, Path(audio), json.loads(joins))))
    else:
        main()
