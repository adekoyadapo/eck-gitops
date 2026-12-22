#!/usr/bin/env python3
"""Fill the ${KEY} placeholders of the kubectl path's manifests.

    render.py <source dir> <output dir> [KEY=value ...]

Every *.yaml file of the source directory is written to the output directory
with each ${KEY} replaced by its value. A placeholder without a value is an
error: a manifest must never reach `kubectl apply` half filled in.
Only names in capital letters count as placeholders, so shell variables in
lower case inside a manifest (a Job script, for instance) are left alone.
"""
import pathlib
import re
import sys

PLACEHOLDER = re.compile(r"\$\{([A-Z][A-Z0-9_]*)\}")


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    source, output = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
    values = {}
    for pair in sys.argv[3:]:
        key, sep, value = pair.partition("=")
        if not sep or not re.fullmatch(r"[A-Z][A-Z0-9_]*", key):
            print(f"render.py: not a KEY=value pair: {pair}", file=sys.stderr)
            return 2
        values[key] = value
    files = sorted(source.glob("*.yaml"))
    if not files:
        print(f"render.py: no *.yaml files in {source}", file=sys.stderr)
        return 1
    output.mkdir(parents=True, exist_ok=True)
    missing = []
    for path in files:
        def fill(match, name=path.name):
            key = match.group(1)
            if key not in values:
                missing.append(f"{name}: ${{{key}}}")
                return match.group(0)
            return values[key]

        (output / path.name).write_text(PLACEHOLDER.sub(fill, path.read_text()))
    if missing:
        print("render.py: no value for: " + ", ".join(sorted(set(missing))), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
