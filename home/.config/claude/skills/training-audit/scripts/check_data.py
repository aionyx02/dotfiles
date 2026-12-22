# /// script
# requires-python = ">=3.9"
# ///
"""Find duplicates, split leakage, label conflicts and empty inputs in a dataset.

Exit codes: 0 clean, 1 findings, 2 could not run.
"""
import argparse
import csv
import hashlib
import json
import random
import sys
import tempfile
import unicodedata
from collections import Counter, defaultdict
from pathlib import Path


class DataError(Exception):
    pass


def read_rows(path):
    """Yield (line number, record)."""
    suffix = path.suffix.lower()
    if suffix not in (".jsonl", ".csv", ".tsv"):
        raise DataError(f"{path}: unsupported format, export to .jsonl first")
    with path.open(encoding="utf-8-sig", newline="") as f:
        if suffix == ".jsonl":
            for n, line in enumerate(f, 1):
                if not line.strip():
                    continue
                try:
                    row = json.loads(line)
                except json.JSONDecodeError as e:
                    raise DataError(f"{path}:{n}: invalid JSON ({e.msg})")
                if not isinstance(row, dict):
                    raise DataError(f"{path}:{n}: expected a JSON object")
                yield n, row
        else:
            csv.field_size_limit(2**31 - 1)
            reader = csv.DictReader(f, delimiter="\t" if suffix == ".tsv" else ",")
            for row in reader:
                yield reader.line_num, row


def as_text(value):
    if value is None:
        return ""
    if isinstance(value, str):
        return value
    return json.dumps(value, ensure_ascii=False, sort_keys=True)


def normalize(text):
    return " ".join(unicodedata.normalize("NFKC", text).split()).casefold()


def load(path, inputs, label, files):
    """Return (rows, problems); each row is (line, input hash, label, preview)."""
    rows, problems = [], []
    for n, row in read_rows(path):
        for field in inputs + ([label] if label else []):
            if field not in row:
                raise DataError(f"{path}:{n}: no field '{field}' (has: {', '.join(map(str, row))})")
        values = [as_text(row[f]) for f in inputs]
        target = as_text(row[label]).strip() if label else None
        if label and not target:
            problems.append(("empty label", n))
        if not any(v.strip() for v in values):
            problems.append(("empty input", n))
            continue
        digest = hashlib.sha256()
        try:
            for v in values:
                if files:
                    part = hashlib.sha256((path.parent / v).read_bytes()).digest()
                else:
                    part = hashlib.sha256(normalize(v).encode("utf-8", "surrogatepass")).digest()
                digest.update(part)
        except OSError:
            problems.append(("unreadable file", n))
            continue
        rows.append((n, digest.digest(), target, " | ".join(values)))
    if not rows and not problems:
        raise DataError(f"{path}: no rows")
    return rows, problems


def check(splits):
    """Return findings as {name: [location, ...]}."""
    found = defaultdict(list)
    seen = defaultdict(list)
    for split, (rows, problems) in splits.items():
        for kind, n in problems:
            found[f"{kind} in {split}"].append(f"line {n}")
        for n, key, target, _ in rows:
            seen[key].append((split, n, target))
    for hits in seen.values():
        where = ", ".join(f"{s}:{n}" for s, n, _ in hits[:6])
        if len(hits) > 6:
            where += f" (+{len(hits) - 6} more)"
        per_split = Counter(s for s, _, _ in hits)
        for split, count in per_split.items():
            if count > 1:
                found[f"duplicate inputs within {split}"].append(where)
        if len(per_split) > 1:
            found["LEAKAGE: same input in train and eval"].append(where)
        if len({t for _, _, t in hits if t}) > 1:
            found["same input, different labels"].append(where)
    return found


def self_test():
    """Plant faults and confirm each is caught, and that clean data passes."""
    clean_train = [{"x": f"example {i}", "y": str(i % 2)} for i in range(20)]
    clean_eval = [{"x": f"held out {i}", "y": str(i % 2)} for i in range(5)]
    cases = {
        "clean data": ([], [], None),
        "leakage": ([], [{"x": "  EXAMPLE 3 ", "y": "1"}], "LEAKAGE"),
        "duplicate": ([{"x": "example 4", "y": "0"}], [], "duplicate"),
        "label conflict": ([{"x": "example 5", "y": "0"}], [], "different labels"),
        "empty input": ([{"x": " ", "y": "0"}], [], "empty input"),
        "empty label": ([{"x": "new", "y": ""}], [], "empty label"),
    }
    ok = True
    with tempfile.TemporaryDirectory() as tmp:
        for name, (extra_train, extra_eval, expected) in cases.items():
            splits = {}
            for split, data in (("train", clean_train + extra_train), ("eval", clean_eval + extra_eval)):
                path = Path(tmp) / f"{split}.jsonl"
                path.write_text("\n".join(map(json.dumps, data)), encoding="utf-8")
                splits[split] = load(path, ["x"], "y", False)
            found = check(splits)
            passed = any(expected in k for k in found) if expected else not found
            ok &= passed
            print(f"{'PASS' if passed else 'FAIL'}  {name}")
    return 0 if ok else 1


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--train", type=Path)
    p.add_argument("--eval", type=Path, help="validation or test split")
    p.add_argument("--input", action="append", help="input field; repeat for several")
    p.add_argument("--label", help="label field")
    p.add_argument("--files", action="store_true", help="input values are file paths; hash their contents")
    p.add_argument("--sample", type=int, default=10, help="random rows to print per split")
    p.add_argument("--seed", type=int, default=0)
    p.add_argument("--self-test", action="store_true")
    args = p.parse_args()
    if args.self_test:
        return self_test()
    if not args.train or not args.input:
        p.error("--train and --input are required")

    splits = {"train": load(args.train, args.input, args.label, args.files)}
    if args.eval:
        splits["eval"] = load(args.eval, args.input, args.label, args.files)

    rng = random.Random(args.seed)
    for split, (rows, problems) in splits.items():
        print(f"== {split}: {len(rows)} usable rows, {len(problems)} row problems")
        if args.label:
            labels = Counter(t for _, _, t, _ in rows)
            print(f"labels: {len(labels)} distinct")
            for target, count in labels.most_common(20):
                print(f"  {count:>8}  {count / len(rows):6.1%}  {target[:60]!r}")
        print("random samples:")
        for n, _, target, preview in rng.sample(rows, min(args.sample, len(rows))):
            suffix = f"  -> {target[:60]!r}" if args.label else ""
            print(f"  line {n}: {preview[:160]!r}{suffix}")
        print()

    found = check(splits)
    print("== findings")
    for name, items in sorted(found.items()):
        print(f"{name}: {len(items)}")
        for item in items[:5]:
            print(f"  {item}")
    if not found:
        print("none")
    if not args.eval:
        print("NOT CHECKED: leakage (no --eval given)")
    if not args.label:
        print("NOT CHECKED: labels (no --label given)")
    return 1 if found else 0


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    try:
        sys.exit(main())
    except (DataError, OSError, UnicodeDecodeError) as e:
        print(f"error: {e}", file=sys.stderr)
        sys.exit(2)
