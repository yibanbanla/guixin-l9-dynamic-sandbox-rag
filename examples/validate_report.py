from __future__ import annotations

import json
from pathlib import Path

from jsonschema import Draft202012Validator


ROOT = Path(__file__).resolve().parents[1]


def main() -> None:
    schema = json.loads((ROOT / "schemas" / "geek_certification_report.schema.json").read_text(encoding="utf-8"))
    report = json.loads((ROOT / "examples" / "report.mock.json").read_text(encoding="utf-8"))
    validator = Draft202012Validator(schema)
    errors = sorted(validator.iter_errors(report), key=lambda error: list(error.path))
    if errors:
        for error in errors:
            path = ".".join(str(part) for part in error.path) or "<root>"
            print(f"{path}: {error.message}")
        raise SystemExit(1)
    print("report schema ok")


if __name__ == "__main__":
    main()
