"""Compare the routing policy with the installed engine capabilities."""

import subprocess
from pathlib import Path

from vox import languages


def supports(code, engine):
    try:
        languages.resolve(code, engine)
    except ValueError:
        return False
    return True


if __name__ == "__main__":
    binary = Path(__file__).parent / ".lake/build/bin/routingPolicy"
    choices = {}
    for row in subprocess.check_output([binary], text=True).splitlines():
        mode, tiny, parakeet, expected = row.split()
        choices[mode, tiny == "true", parakeet == "true"] = expected
    assert len(choices) == 8
    catalog = languages.languages()
    for entry in catalog:
        code = entry["code"]
        tiny = supports(code, "tinyasr")
        parakeet = supports(code, "parakeet")
        for mode in languages.MODES:
            target = choices[mode, tiny, parakeet]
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
    print(f"Both modes agree with Lean for all {len(catalog)} catalog entries.")
