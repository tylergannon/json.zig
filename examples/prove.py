#!/usr/bin/env python3
"""Check json.zig against implementations it did not write.

    zig build prove
    uv run --with jsonschema examples/prove.py <path to json-example> [--cases N] [--seed S]

The judges are the `jsonschema` package (a third-party JSON Schema validator), Python's own
JSON parser, and the JSONTestSuite corpus. Four questions, each over many inputs:

  encode    Is everything the encoder writes valid JSON that fits the schema we publish, and
            does decoding it give the same value back?
  accept    Does the decoder accept every document the validator says fits the schema, and
            keep every value exactly?
  reject    Does the decoder reject every document the validator says does not fit?
  corpus    Does the decoder reject all of JSONTestSuite's invalid JSON, and agree with the
            validator on the valid files?

A disagreement fails the run unless it falls under a rule in KNOWN, which lists the places
where json.zig is deliberately stricter than JSON Schema. Each rule is reported with a count.
"""

import argparse
import io
import json
import os
import random
import subprocess
import sys
import tarfile
import urllib.request
from collections import Counter

import jsonschema

GENERATED = ["review", "drawing", "order", "tree"]  # `generate` has no notion of maps
TYPES = GENERATED + ["env", "strings", "numbers", "integers", "flags", "grid", "dict"]

JTS_COMMIT = "1ef36fa01286573e846ac449e8683f8833c5b26a"
JTS_URL = f"https://codeload.github.com/nst/JSONTestSuite/tar.gz/{JTS_COMMIT}"
JTS_FILES = 318

MAX_DEPTH = 64  # json.max_depth
MAX_MAP_ENTRIES = 256  # json.Map(V).max_entries


class DuplicateKey(ValueError):
    pass


def no_duplicates(pairs):
    keys = [k for k, _ in pairs]
    if len(keys) != len(set(keys)):
        raise DuplicateKey()
    return dict(pairs)


def reject_constant(name):
    raise ValueError(name)  # NaN and Infinity are not JSON


def parse(text, duplicates=False):
    """Python's parser, with its extension to JSON (NaN, Infinity) turned off. A repeated
    key raises DuplicateKey unless `duplicates` is set, in which case the last one wins."""
    hook = None if duplicates else no_duplicates
    return json.loads(text, object_pairs_hook=hook, parse_constant=reject_constant)


def same(a, b):
    """Equal values, where 1 and 1.0 are the same number but True is not 1."""
    if isinstance(a, bool) or isinstance(b, bool):
        return type(a) is type(b) and a == b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        # A float field holds the nearest f64, so an integer literal past 2^53 is rounded.
        if isinstance(a, float) or isinstance(b, float):
            return float(a) == float(b)
        return a == b
    if type(a) is not type(b):
        return False
    if isinstance(a, dict):
        return a.keys() == b.keys() and all(same(a[k], b[k]) for k in a)
    if isinstance(a, list):
        return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    return a == b


def depth(v):
    if isinstance(v, dict):
        return 1 + max((depth(x) for x in v.values()), default=0)
    if isinstance(v, list):
        return 1 + max((depth(x) for x in v), default=0)
    return 0


def walk(v):
    yield v
    if isinstance(v, dict):
        for x in v.values():
            yield from walk(x)
    elif isinstance(v, list):
        for x in v:
            yield from walk(x)


# --- places where json.zig is deliberately stricter than JSON Schema -------------------------
#
# Each rule: (name, why, predicate(schema, value, source text or None)). A document the
# validator accepts and the decoder rejects is excused only when a predicate matches.


def whole_number_written_as_float(schema, value, text):
    return any(isinstance(x, float) and x.is_integer() for x in walk(value))


def nested_too_deep(schema, value, text):
    return depth(value) > MAX_DEPTH


def map_too_large(schema, value, text):
    return any(isinstance(x, dict) and len(x) > MAX_MAP_ENTRIES for x in walk(value))


def number_outside_f64(schema, value, text):
    return any(
        (isinstance(x, float) and (x != x or x in (float("inf"), float("-inf"))))
        or (isinstance(x, int) and not isinstance(x, bool) and abs(x) > 2**1023)
        for x in walk(value)
    )


KNOWN = [
    (
        "whole number written as a float",
        "JSON Schema counts 1.0 as an integer; an integer field only takes integer syntax",
        whole_number_written_as_float,
    ),
    ("nested deeper than 64", "json.max_depth", nested_too_deep),
    ("map with more than 256 keys", "json.Map(V).max_entries", map_too_large),
    ("number outside f64", "a float field rejects a literal that overflows f64", number_outside_f64),
]


class Prover:
    def __init__(self, exe, cases, seed):
        self.exe = exe
        self.cases = cases
        self.rng = random.Random(seed)
        self.seed = seed
        self.failures = []
        self.excused = Counter()
        self.schemas = {}
        self.validators = {}
        for t in TYPES:
            loose = json.loads(self.run("schema", t))
            strict = json.loads(self.run("schema", t, "--keywords"))
            for s in (loose, strict):
                jsonschema.Draft202012Validator.check_schema(s)
            self.schemas[t] = strict
            # The keyword schema carries every limit the decoder enforces, so it is the judge.
            self.validators[t] = jsonschema.Draft202012Validator(strict)
            self.validators[t, "default"] = jsonschema.Draft202012Validator(loose)

    def run(self, *args, stdin=None):
        p = subprocess.run([self.exe, *args], input=stdin, capture_output=True)
        if p.returncode != 0:
            raise RuntimeError(f"json-example {' '.join(args)} exited {p.returncode}: {p.stderr[:300]!r}")
        return p.stdout.decode("utf-8")

    def batch(self, t, lines):
        out = self.run("batch", t, stdin=("\n".join(lines) + "\n").encode("utf-8"))
        results = [line.split("\t", 1) for line in out.split("\n")[:-1]]
        if len(results) != len(lines):
            raise RuntimeError(f"batch {t}: sent {len(lines)} documents, got {len(results)} results")
        return results

    def fail(self, phase, t, what, doc):
        self.failures.append((phase, t, what, doc if len(doc) <= 400 else doc[:400] + "..."))

    def fits(self, t, value):
        return self.validators[t].is_valid(value)

    def excuse(self, t, value, text=None):
        for name, _, predicate in KNOWN:
            if predicate(self.schemas[t], value, text):
                self.excused[name] += 1
                return True
        return False

    # --- encode -------------------------------------------------------------------------

    def encode(self):
        total = 0
        for t in GENERATED:
            lines = self.run("generate", t, str(self.cases), str(self.seed)).split("\n")[:-1]
            results = self.batch(t, lines)
            for line, (verdict, rest) in zip(lines, results):
                total += 1
                try:
                    value = parse(line)
                except ValueError as e:
                    self.fail("encode", t, f"encoder output is not valid JSON ({e})", line)
                    continue
                for which in (t, (t, "default")):
                    error = jsonschema.exceptions.best_match(self.validators[which].iter_errors(value))
                    if error is not None:
                        self.fail("encode", t, f"encoder output does not fit our schema: {error.message[:120]}", line)
                if verdict != "ok":
                    self.fail("encode", t, f"decoder rejects the encoder's own output ({rest})", line)
                elif rest != line:
                    self.fail("encode", t, "decode then encode changed the bytes", line)
        return total

    # --- instances from the schema --------------------------------------------------------

    STRINGS = [
        "", "a", "plain text", "café", "東京", "🚲 ride", 'quote " inside', "back\\slash",
        "line\nbreak", "tab\there", "nul\u0000byte", "\u2028separator", "/slash", "\u007f",
        "é" * 40, "x" * 300, "\ud83d\ude00".encode("utf-16", "surrogatepass").decode("utf-16"),
    ]
    FLOATS = [0.0, -0.0, 1.5, -2.25, 0.1, 1e-7, 123456.789, 1e21, 1.7976931348623157e308, 5e-324, 2.5e-310]

    def make(self, schema, root, level=0):
        r = self.rng
        if "$ref" in schema:
            return self.make(root["$defs"][schema["$ref"].rsplit("/", 1)[1]], root, level)
        if "anyOf" in schema:
            return self.make(r.choice(schema["anyOf"]), root, level)
        if "enum" in schema:
            return r.choice(schema["enum"])
        kind = schema["type"]
        if kind == "null":
            return None
        if kind == "boolean":
            return r.random() < 0.5
        if kind == "string":
            return r.choice(self.STRINGS)
        if kind == "number":
            pick = r.random()
            if pick < 0.4:
                return r.choice(self.FLOATS)
            if pick < 0.5:
                return r.randint(-1000, 1000)  # an integer literal in a float field
            return r.uniform(-1e6, 1e6)
        if kind == "integer":
            lo, hi = schema["minimum"], schema["maximum"]
            return r.choice([lo, hi, 0 if lo <= 0 <= hi else lo, r.randint(lo, hi), r.randint(max(lo, -50), min(hi, 50))])
        if kind == "array":
            lo = schema.get("minItems", 0)
            hi = schema.get("maxItems", 5)
            if level > 8:
                hi = lo
            return [self.make(schema["items"], root, level + 1) for _ in range(r.randint(lo, max(lo, hi)))]
        if kind == "object":
            if "properties" in schema:
                names = list(schema["properties"])
                r.shuffle(names)  # the decoder must not care about key order
                return {n: self.make(schema["properties"][n], root, level + 1) for n in names}
            keys = r.sample(self.STRINGS + ["HOME", "PATH", "k1", "k2"], r.randint(0, 6))
            return {k: self.make(schema["additionalProperties"], root, level + 1) for k in keys}
        raise ValueError(f"schema node not understood: {schema}")

    def write(self, value):
        """Serialize with Python, varying escapes and whitespace. One line per document."""
        r = self.rng
        separators = r.choice([(",", ":"), (", ", ": "), (" ,  ", " :\t")])
        return json.dumps(value, ensure_ascii=r.random() < 0.5, separators=separators, allow_nan=False)

    # --- accept ---------------------------------------------------------------------------

    def accept(self):
        total = 0
        for t in TYPES:
            values = [self.make(self.schemas[t], self.schemas[t]) for _ in range(self.cases)]
            for v in values:
                if not self.fits(t, v):
                    raise RuntimeError(f"harness bug: generated {t} instance does not fit its schema: {v!r}")
            lines = [self.write(v) for v in values]
            for value, line, (verdict, rest) in zip(values, lines, self.batch(t, lines)):
                total += 1
                if verdict != "ok":
                    if not self.excuse(t, value, line):
                        self.fail("accept", t, f"validator accepts, decoder rejects ({rest})", line)
                elif not same(parse(rest), value):
                    self.fail("accept", t, f"value changed in decoding: got {rest[:200]}", line)
        return total

    # --- reject ---------------------------------------------------------------------------

    REPLACEMENTS = [None, True, False, 0, 1, -1, 0.5, 1.0, "", "zzz", [], {}, [None], {"type": "rect"},
                    2**8, 2**16, 2**32, 2**63, 2**64, -(2**63) - 1, 2**31, -(2**31) - 1]

    def mutate(self, value):
        """Change one random place in a copy of `value`."""
        r = self.rng
        value = json.loads(json.dumps(value))
        holders = [(None, None)]  # (container, key); (None, None) is the root

        def collect(v):
            if isinstance(v, dict):
                for k in v:
                    holders.append((v, k))
                    collect(v[k])
            elif isinstance(v, list):
                for i in range(len(v)):
                    holders.append((v, i))
                    collect(v[i])

        collect(value)
        container, key = r.choice(holders)
        target = value if container is None else container[key]
        op = r.random()
        if isinstance(target, dict) and op < 0.35:
            if target and r.random() < 0.5:
                del target[r.choice(list(target))]
            else:
                target[r.choice(["extra", "type", "", "Type", "name "])] = r.choice(self.REPLACEMENTS)
            return value
        if isinstance(target, list) and op < 0.35:
            if target and r.random() < 0.5:
                target.pop(r.randrange(len(target)))
            else:
                target.append(r.choice(self.REPLACEMENTS + [target[0]] if target else self.REPLACEMENTS))
            return value
        replacement = r.choice(self.REPLACEMENTS)
        if container is None:
            return replacement
        container[key] = replacement
        return value

    def reject(self):
        total = wrong = 0
        for t in TYPES:
            values = []
            for _ in range(self.cases):
                v = self.make(self.schemas[t], self.schemas[t])
                for _ in range(self.rng.choice([1, 1, 1, 2])):
                    v = self.mutate(v)
                values.append(v)
            lines = [self.write(v) for v in values]
            for value, line, (verdict, rest) in zip(values, lines, self.batch(t, lines)):
                total += 1
                should_fit = self.fits(t, value)
                if not should_fit:
                    wrong += 1
                if should_fit and verdict != "ok":
                    if not self.excuse(t, value, line):
                        self.fail("reject", t, f"validator accepts, decoder rejects ({rest})", line)
                elif not should_fit and verdict == "ok":
                    self.fail("reject", t, f"validator rejects, decoder accepts as {rest[:200]}", line)
                elif should_fit and not same(parse(rest), value):
                    self.fail("reject", t, f"value changed in decoding: got {rest[:200]}", line)
        return total, wrong

    # --- corpus ---------------------------------------------------------------------------

    def corpus_files(self, cache):
        path = os.path.join(cache, f"JSONTestSuite-{JTS_COMMIT}.tar.gz")
        if not os.path.exists(path):
            os.makedirs(cache, exist_ok=True)
            with urllib.request.urlopen(JTS_URL) as response:
                data = response.read()
            with open(path, "wb") as f:
                f.write(data)
        files = {}
        with tarfile.open(path) as tar:
            for member in tar:
                if "/test_parsing/" in member.name and member.name.endswith(".json"):
                    files[os.path.basename(member.name)] = tar.extractfile(member).read()
        if len(files) != JTS_FILES:
            raise RuntimeError(f"expected {JTS_FILES} JSONTestSuite files, found {len(files)}")
        return files

    def corpus(self, cache):
        counts = Counter()
        for name, data in sorted(self.corpus_files(cache).items()):
            kind = name[0]
            repeated_key = False
            try:
                value = parse(data.decode("utf-8"))
                parsed = True
            except DuplicateKey:
                # RFC 8259 allows a repeated key; json.zig rejects it for every type.
                value, parsed, repeated_key = parse(data.decode("utf-8"), duplicates=True), True, True
            except (ValueError, RecursionError):
                value, parsed = None, False
            accepted_by = []
            for t in TYPES:
                p = subprocess.run([self.exe, "convert", t], input=data, capture_output=True)
                counts[kind, "runs"] += 1
                if p.returncode not in (0, 1):
                    self.fail("corpus", t, f"{name}: crashed or misbehaved, exit {p.returncode}: {p.stderr[:200]!r}", name)
                    continue
                ok = p.returncode == 0
                if ok:
                    accepted_by.append(t)
                if kind == "n":
                    if ok:
                        self.fail("corpus", t, f"{name}: invalid JSON accepted as {p.stdout[:200]!r}", name)
                    continue
                if not parsed:
                    # Python cannot read it (i_ files only). Nothing to compare the value with.
                    if kind == "y":
                        self.fail("corpus", t, f"{name}: harness bug, Python cannot parse a y_ file", name)
                    continue
                if ok and not same(parse(p.stdout.decode("utf-8")), value):
                    self.fail("corpus", t, f"{name}: value changed in decoding: {p.stdout[:200]!r}", name)
                if repeated_key:
                    if ok:
                        self.fail("corpus", t, f"{name}: repeated key accepted", name)
                    elif self.fits(t, value):
                        self.excused["repeated object key"] += 1
                    continue
                if kind == "y":
                    should_fit = self.fits(t, value)
                    if should_fit and not ok and not self.excuse(t, value):
                        self.fail("corpus", t, f"{name}: validator accepts, decoder rejects ({p.stderr.decode()[:120].strip()})", name)
                    if not should_fit and ok:
                        self.fail("corpus", t, f"{name}: validator rejects, decoder accepts", name)
            counts[kind, "files"] += 1
            if accepted_by:
                counts[kind, "decoded"] += 1
        return counts


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("exe")
    ap.add_argument("--cases", type=int, default=2000, help="documents per type in each phase")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--cache", default=".zig-cache/prove")
    args = ap.parse_args()

    p = Prover(os.path.abspath(args.exe), args.cases, args.seed)
    print(f"judges: jsonschema {__import__('importlib.metadata').metadata.version('jsonschema')}, "
          f"Python {sys.version.split()[0]} json, JSONTestSuite {JTS_COMMIT[:8]}; seed {args.seed}")

    n = p.encode()
    print(f"encode  {n} encoded values: valid JSON, fit the schema, decode back to the same bytes")
    n = p.accept()
    print(f"accept  {n} documents the validator accepts: decoded with every value intact")
    n, wrong = p.reject()
    print(f"reject  {n} mutated documents, {wrong} of which the validator rejects: decoder agrees on each")
    c = p.corpus(args.cache)
    print(f"corpus  {c['n', 'files']} invalid files rejected by all {len(TYPES)} types; "
          f"{c['y', 'files']} valid files agree with the validator ({c['y', 'decoded']} decoded by some type); "
          f"{c['i', 'files']} implementation-defined files handled without a crash")

    if p.excused:
        print("\nstricter than JSON Schema on purpose (validator accepts, decoder rejects):")
        why = {name: reason for name, reason, _ in KNOWN}
        why["repeated object key"] = "RFC 8259 allows it; the decoder reports DuplicateKey"
        for name, count in p.excused.most_common():
            print(f"  {count:6}  {name}: {why[name]}")

    if p.failures:
        def label(phase, what):
            if phase == "corpus":
                what = what.split(": ", 1)[1]  # drop the file name
            for cut in (" (", ": ", " as "):
                what = what.split(cut)[0]
            return what

        by_kind = Counter((phase, label(phase, what)) for phase, _, what, _ in p.failures)
        print(f"\nFAILED: {len(p.failures)} disagreements")
        for (phase, what), count in by_kind.most_common():
            print(f"  {count:6}  [{phase}] {what}")
        print("\nfirst examples:")
        seen = Counter()
        for phase, t, what, doc in p.failures:
            k = (phase, t, label(phase, what))
            seen[k] += 1
            if seen[k] <= 2 and sum(1 for v in seen.values() if v) <= 40:
                print(f"  [{phase}] {t}: {what}\n      {doc}")
        sys.exit(1)
    print("\nno disagreements")


if __name__ == "__main__":
    main()
