#!/usr/bin/env python3
"""Check codec.zig against implementations it did not write.

    zig build prove
    uv run --with jsonschema examples/prove.py <path to codec-example> [--cases N] [--seed S]

The judges are the `jsonschema` package (a third-party JSON Schema validator), Python's own
JSON parser, the JSONTestSuite corpus, and `@toon-format/toon`, the reference TOON
implementation (run with Node; fetched with npm the first time). Five questions, each over
many inputs:

  encode    Is everything the encoder writes valid JSON that fits the schema we publish, and
            does decoding it give the same value back?
  accept    Does the decoder accept every document the validator says fits the schema, and
            keep every value exactly?
  reject    Does the decoder reject every document the validator says does not fit?
  corpus    Does the decoder reject all of JSONTestSuite's invalid JSON, and agree with the
            validator on the valid files?
  toon      Does the reference TOON decoder read everything the TOON encoder writes back to
            the value our JSON encoder writes, and does the reference TOON encoder write that
            value byte for byte the same way?

A disagreement fails the run unless it falls under a rule in KNOWN, which lists the places
where codec.zig is deliberately stricter than JSON Schema, or under TOON_KNOWN, which lists
where its TOON differs from the reference encoder's. Each rule is reported with a count.
"""

import argparse
import io
import json
import os
import random
import re
import subprocess
import sys
import tarfile
import urllib.request
from collections import Counter

import jsonschema

GENERATED = ["review", "drawing", "order", "tree", "issues"]  # `generate` has no notion of maps
TYPES = GENERATED + ["env", "fleet", "strings", "numbers", "integers", "flags", "grid", "dict"]
# Judged in the toon phase only. `crew`, `sessions`, `tail`, and `jobs` have fields that are
# not required: their JSON round trip writes a null there as an absent key, which the accept
# and reject phases would report as a changed value. The toon phase compares our TOON with our
# own JSON, so it is unaffected.
TOON_TYPES = TYPES + ["crew", "sessions", "tail", "jobs"]
TABULAR_NULL_MODES = ["strict", "fill_cells", "drop_null_columns"]

JTS_COMMIT = "1ef36fa01286573e846ac449e8683f8833c5b26a"
JTS_URL = f"https://codeload.github.com/nst/JSONTestSuite/tar.gz/{JTS_COMMIT}"
JTS_FILES = 318

TOON_PACKAGE = "@toon-format/toon"
TOON_VERSION = "4.4.0"  # the release for TOON specification 4.4, codec.toon_spec_version
# Each batch of documents is encoded and judged once per entry: delimiter, indent.
TOON_OPTIONS = [("comma", 2), ("tab", 2), ("pipe", 4)]

MAX_DEPTH = 64  # codec.max_depth
MAX_MAP_ENTRIES = 256  # codec.Map(V).max_entries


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


# --- places where codec.zig is deliberately stricter than JSON Schema -------------------------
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
    ("nested deeper than 64", "codec.max_depth", nested_too_deep),
    ("map with more than 256 keys", "codec.Map(V).max_entries", map_too_large),
    ("number outside f64", "a float field rejects a literal that overflows f64", number_outside_f64),
]


# --- places where our TOON differs from the reference encoder's -----------------------------
#
# Each rule: (name, why, predicate(our TOON, the reference encoder's TOON, our JSON)). Both
# decode to the same value in the reference decoder; a rule excuses only the difference in bytes.

LONG_INTEGER = re.compile(r"-?[0-9]{16,}")


def integer_past_2_53(ours, reference, document):
    """The texts are the same once every long integer is rounded to the nearest f64."""
    def rounded(text):
        return LONG_INTEGER.sub(lambda m: repr(float(m.group())), text)
    return rounded(ours) == rounded(reference)


INDEX_KEY = re.compile(r"0|[1-9][0-9]{0,9}")


def javascript_reorders_keys(ours, reference, document):
    """Some object in our JSON has its keys in an order a JavaScript object cannot hold:
    keys that are array indices come first there, in ascending order."""
    found = []

    def is_index(k):
        return INDEX_KEY.fullmatch(k) is not None and int(k) < 2**32 - 1

    def check(pairs):
        keys = [k for k, _ in pairs]
        hoisted = sorted((k for k in keys if is_index(k)), key=int) + [k for k in keys if not is_index(k)]
        if hoisted != keys:
            found.append(keys)
        return dict(pairs)

    json.loads(document, object_pairs_hook=check)
    return bool(found)


TOON_KNOWN = [
    (
        "keys JavaScript reorders",
        "the reference implementation reads our JSON into JavaScript objects, which move keys "
        'like "42" ahead of the others; we keep the order of the value',
        javascript_reorders_keys,
    ),
    (
        "integer past 2^53 written exactly",
        "the reference implementation holds numbers as f64 and rounds them; "
        "an integer field keeps every digit",
        integer_past_2_53,
    ),
]


class Prover:
    def __init__(self, exe, cases, seed):
        self.exe = exe
        self.cases = cases
        self.rng = random.Random(seed)
        self.seed = seed
        self.failures = []
        self.excused = Counter()
        self.toon_excused = Counter()
        self.schemas = {}
        self.validators = {}
        for t in TOON_TYPES:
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
            raise RuntimeError(f"codec-example {' '.join(args)} exited {p.returncode}: {p.stderr[:300]!r}")
        return p.stdout.decode("utf-8")

    def batch(self, t, lines, *options):
        out = self.run("batch", t, *options, stdin=("\n".join(lines) + "\n").encode("utf-8"))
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
        # Strings TOON must quote, and near misses it must not (specification §7.2, §7.3).
        "true", "false", "null", "True", "42", "-3.14", "05", "+1", "1e-6", "1E5", "0x10", "1.", ".5",
        "1_000", "-", "-x", "# heading", "a#b", " lead", "trail ", "\ttab lead", "a:b", "a, b", "a|b",
        "[x]", "{x}", "]", "\ufeffbom", "under_score", "dotted.key", "has-hyphen", "9lives", "back\rreturn",
        "\u000bvertical", "\u001funit",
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
                required = schema.get("required", names)
                # A key that is not required is left out half the time.
                names = [n for n in names if n in required or r.random() < 0.5]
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
                # RFC 8259 allows a repeated key; codec.zig rejects it for every type.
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


    # --- toon -----------------------------------------------------------------------------

    def toon_package(self, cache):
        """The reference implementation, installed once into the cache directory."""
        prefix = os.path.join(cache, "toon")
        package = os.path.join(prefix, "node_modules", *TOON_PACKAGE.split("/"))
        installed = None
        if os.path.exists(os.path.join(package, "package.json")):
            with open(os.path.join(package, "package.json")) as f:
                installed = json.load(f)["version"]
        if installed != TOON_VERSION:
            os.makedirs(prefix, exist_ok=True)
            subprocess.run(
                ["npm", "install", "--silent", "--no-audit", "--no-fund", "--prefix", prefix,
                 f"{TOON_PACKAGE}@{TOON_VERSION}"],
                check=True,
            )
        return package

    def alike(self, value, make_null_col=False):
        """A copy of `value` in which, at random, the members of an array or object are made
        the same shape: all null or all objects, with the keys of the first in shuffled order.
        When `make_null_col` is set, also nulls out a shared optional column across every row
        so `drop_null_columns` gets dense coverage."""
        r = self.rng
        if isinstance(value, list):
            members = [self.alike(x, make_null_col) for x in value]
        elif isinstance(value, dict):
            members = [self.alike(x, make_null_col) for x in value.values()]
        else:
            return value
        first = members[0] if members else None
        if (first is None or isinstance(first, dict)) and r.random() < 0.5:
            for i, m in enumerate(members):
                if first is None or not isinstance(m, dict) or m.keys() != first.keys():
                    m = json.loads(json.dumps(first))
                if isinstance(m, dict):
                    keys = list(m)
                    r.shuffle(keys)
                    m = {k: m[k] for k in keys}
                members[i] = m
        return members if isinstance(value, list) else dict(zip(value, members))

    def targeted_toon_lines(self, t):
        """Deterministic edge-case documents ensuring every TOON option and fallback fires."""
        if t == "jobs":
            return [
                # All-null column + all-null nested group + empty row slices + empty map entry + union arms + all-null table + differing keyed structs
                json.dumps({
                    "project": "",
                    "jobs": [
                        {"id": "j1", "status": "done", "meta": {"host": None, "zone": None}, "artifacts": []},
                        {"id": "j2", "status": "running", "meta": {"host": None, "zone": None}, "artifacts": []},
                    ],
                    "steps": [
                        {"type": "build", "name": "compile"},
                        {"type": "deploy", "name": "release"},
                    ],
                    "blanks": [{"a": None, "b": None}, {"a": None, "b": None}],
                    "warnings": [],
                    "tags": [],
                    "buckets": {"empty": [], "ready": [1, 2]},
                    "endpoints": {
                        "primary": {"host": "a.example", "tls_note": None},
                        "backup": {"host": "b.example", "proxy_note": None},
                    },
                }),
                # Partial-null nested group + non-empty row slice on one row + null tags vs empty tags
                json.dumps({
                    "project": "alpha",
                    "note": "hi",
                    "jobs": [
                        {"id": "j1", "status": "done", "owner": "ada", "meta": {"host": "h1", "zone": None}, "artifacts": ["a.bin"]},
                        {"id": "j2", "status": "queued", "meta": {"host": None, "zone": None}, "artifacts": []},
                    ],
                    "steps": [
                        {"type": "build", "name": "compile", "target": "x86_64"},
                        {"type": "deploy", "name": "release"},
                    ],
                    "blanks": [{"a": 1, "b": None}, {"a": None, "b": None}],
                    "warnings": ["slow"],
                    "buckets": {"empty": []},
                }),
                # Differing union arms with same-tag optional null
                json.dumps({
                    "project": "beta",
                    "jobs": [
                        {"id": "j1", "status": "done", "owner": "ada", "meta": {"host": None, "zone": None}, "artifacts": []},
                        {"id": "j2", "status": "done", "meta": {"host": None, "zone": None}, "artifacts": []},
                    ],
                    "steps": [
                        {"type": "build", "name": "a"},
                        {"type": "build", "name": "b", "target": "arm64"},
                    ],
                    "blanks": [{"a": None, "b": None}],
                    "warnings": [],
                    "buckets": {},
                }),
            ]
        if t == "crew":
            return [
                json.dumps({
                    "members": [
                        {"name": "Ada", "callsign": "Lark"},
                        {"name": "Grace", "home": {"x": 3, "y": 4}},
                        {"name": "Linus"},
                    ],
                    "by_role": {
                        "pilot": {"name": "Ada", "callsign": "Lark"},
                        "engineer": {"name": "Grace"},
                    },
                }),
                json.dumps({
                    "members": [
                        {"name": "Ada"},
                        {"name": "Grace", "callsign": "Wren"},
                    ],
                    "by_role": {
                        "pilot": {"name": "Ada", "home": {"x": 1, "y": 2}},
                        "engineer": {"name": "Grace"},
                    },
                }),
            ]
        if t == "sessions":
            return [
                json.dumps({
                    "sessions": [
                        {"id": "s1", "state": "open", "release": "cur", "started_ms": 1},
                        {"id": "s2", "state": "open", "release": "cur", "effort": "low", "started_ms": 2},
                    ]
                }),
            ]
        if t == "review":
            return [
                json.dumps({
                    "verdict": "revise",
                    "confidence": 0.5,
                    "findings": [
                        {"file": "a.zig", "line": 1, "severity": "note", "message": "m1", "suggestion": None},
                        {"file": "b.zig", "line": 2, "severity": "warning", "message": "m2", "suggestion": None},
                    ],
                    "summary": "ok",
                }),
            ]
        if t == "tail":
            return [
                json.dumps({"cursor": 7, "span": {"from": None, "to": None}}),
                json.dumps({
                    "cursor": 7,
                    "span": {"from": {"seq": 1, "at_ms": 10}, "to": {"seq": 2, "at_ms": 20}},
                }),
            ]
        return []

    def toon(self, cache):
        judge = os.path.join(os.path.dirname(os.path.abspath(__file__)), "toon_judge.mjs")
        package = self.toon_package(cache)
        schema_dir = os.path.join(cache, "schemas")
        os.makedirs(schema_dir, exist_ok=True)
        counts = Counter()
        for t in TOON_TYPES:
            schema_path = os.path.join(schema_dir, f"{t}.schema.json")
            with open(schema_path, "w") as sf:
                json.dump(self.schemas[t], sf)

            lines = list(self.targeted_toon_lines(t))
            if t in GENERATED:
                lines += self.run("generate", t, str(self.cases), str(self.seed)).split("\n")[:-1]
            lines += [self.write(self.make(self.schemas[t], self.schemas[t])) for _ in range(self.cases)]
            lines += [self.write(self.alike(self.make(self.schemas[t], self.schemas[t]))) for _ in range(self.cases)]

            # All 6 option combinations on default (comma, 2) + all 3 delimiters on strict & drop+omit.
            runs = []
            for d, ind in TOON_OPTIONS:
                runs.append((d, ind, "strict", False))
            for mode in TABULAR_NULL_MODES:
                for omit in (False, True):
                    if (mode, omit) == ("strict", False):
                        continue
                    runs.append(("comma", 2, mode, omit))
            for d, ind in TOON_OPTIONS[1:]:
                if t in ("review", "drawing", "order", "issues", "fleet", "crew", "sessions", "tail", "jobs"):
                    runs.append((d, ind, "drop_null_columns", True))

            for delimiter, indent, tabular_nulls, omit_empty in runs:
                extra = ["--tabular-nulls", tabular_nulls]
                if omit_empty:
                    extra.append("--omit-empty-slices")
                results = self.batch(t, lines, "--toon", "--delimiter", delimiter, "--indent", str(indent), *extra)
                # Lines the JSON decoder rejects are the `accept` phase's business, not this one's.
                cases = [rest for verdict, rest in results if verdict == "ok"]
                p = subprocess.run(
                    ["node", judge, package, delimiter, str(indent), tabular_nulls, "1" if omit_empty else "0", schema_path],
                    input=("\n".join(cases) + "\n").encode("utf-8"), capture_output=True,
                )
                if p.returncode != 0:
                    raise RuntimeError(f"toon judge exited {p.returncode}: {p.stderr[:400]!r}")
                verdicts = p.stdout.decode("utf-8").split("\n")[:-1]
                if len(verdicts) != len(cases):
                    raise RuntimeError(f"toon judge: sent {len(cases)} cases, got {len(verdicts)} verdicts")
                for case, verdict in zip(cases, verdicts):
                    counts["cases"] += 1
                    counts[f"mode:{tabular_nulls}"] += 1
                    if omit_empty:
                        counts["omit_empty_slices"] += 1
                    document, text = case.split("\t", 1)
                    ours = json.loads(text)
                    counts["tables"] += bool(re.search(r"\[[0-9]+[\t|]?\]\{", ours))
                    counts["keyed tables"] += bool(re.search(r"\[[0-9]+:[\t|]?\]\{", ours))
                    counts["lists"] += bool(re.search(r"^ *- ", ours, re.M))
                    kind, _, detail = verdict.partition("\t")
                    if kind == "ok":
                        st = json.loads(detail)
                        for k, v in st.items():
                            counts[f"stat:{k}"] += v
                        continue
                    shown = f"{document}\n      our TOON ({delimiter}, indent {indent}, {tabular_nulls}, omit={omit_empty}): {text}"
                    if kind == "decode-error":
                        self.fail("toon", t, f"reference decoder rejects our TOON ({detail[:160]})", shown)
                    elif kind == "decode-differs":
                        self.fail("toon", t, f"reference decoder reads a different value: {detail[:200]}", shown)
                    else:
                        reference = json.loads(detail)
                        for name, _, predicate in TOON_KNOWN:
                            if predicate(ours, reference, document):
                                self.toon_excused[name] += 1
                                break
                        else:
                            self.fail("toon", t, f"reference encoder writes it differently: {detail[:300]}", shown)

        # Fail on zero coverage of any new behaviour or fallback.
        for stat in ("omittedSlices", "promotedTables", "promotedKeyed", "droppedTables", "dropFallbackFill", "fallbackStrict"):
            if counts[f"stat:{stat}"] == 0:
                self.fail("toon", "(coverage)", f"zero coverage for {stat}", "")
        return counts, package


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

    c, package = p.toon(args.cache)
    with open(os.path.join(package, "package.json")) as f:
        version = json.load(f)["version"]
    print(f"toon    {c['cases']} TOON documents ({c['tables']} with a table, {c['keyed tables']} with a keyed table, "
          f"{c['lists']} with a list): {TOON_PACKAGE} {version} decodes each to the expected value "
          f"and encodes that value to the same bytes, but for the differences listed below")
    print(f"        modes: strict {c['mode:strict']}, fill_cells {c['mode:fill_cells']}, "
          f"drop_null_columns {c['mode:drop_null_columns']}; omit_empty_slices {c['omit_empty_slices']}")
    print(f"        coverage: {c['stat:promotedTables']} tables + {c['stat:promotedKeyed']} keyed tables promoted, "
          f"{c['stat:droppedTables']} tables with dropped null columns, {c['stat:dropFallbackFill']} drop->fill fallbacks, "
          f"{c['stat:fallbackStrict']} fill->strict fallbacks, {c['stat:omittedSlices']} omitted empty slices")

    if p.toon_excused:
        print("\ndifferent from the reference TOON encoder on purpose (same value, different bytes):")
        why = {name: reason for name, reason, _ in TOON_KNOWN}
        for name, count in p.toon_excused.most_common():
            print(f"  {count:6}  {name}: {why[name]}")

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
