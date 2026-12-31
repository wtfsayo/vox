"""Compare the routing policy with the installed engine capabilities."""

import subprocess
from pathlib import Path

from vox import languages, selection


def supports(code, engine):
    try:
        languages.resolve(code, engine)
    except ValueError:
        return False
    return True


if __name__ == "__main__":
    binary = Path(__file__).parent / ".lake/build/bin/routingPolicy"
    choices = {}
    cases = set()
    for row in subprocess.check_output([binary], text=True).splitlines():
        if row.startswith("eligible "):
            *args, expected = [word == "true" for word in row.split()[1:]]
            assert selection.eligible(*args) == expected, row
            cases.add(tuple(args))
            continue
        mode, tiny, parakeet, expected = row.split()
        choices[mode, tiny == "true", parakeet == "true"] = expected
    assert len(choices) == 8
    assert len(cases) == 16
    catalog = languages.languages()
    for entry in catalog:
        code = entry["code"]
        tiny = supports(code, "tinyasr")
        quality = "ultra" if languages.MLX else "parakeet"
        parakeet = supports(code, quality)
        for mode in languages.MODES:
            target = choices[mode, tiny, parakeet]
            if target == "parakeet":
                target = quality
            default = languages.resolve(code)
            expected = (
                default if target == "original" else languages.resolve(code, target)
            )
            actual = languages.resolve(code, mode=mode)
            assert (actual.code, actual.engine, actual.token, actual.pack) == (
                expected.code,
                expected.engine,
                expected.token,
                expected.pack,
            ), (entry, mode, actual, expected)
    print(
        f"Lean matches both modes for {len(catalog)} entries and {len(cases)} eligibility cases."
    )
