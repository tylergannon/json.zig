// Judges TOON written by codec.zig with the reference implementation, @toon-format/toon.
// examples/prove.py runs it; it is not meant to be run by hand.
//
//   node examples/toon_judge.mjs <package dir> <comma|tab|pipe> <indent> [absent-null]
//
// With `absent-null` the TOON was written with `absent_as_null`: it has a null where our JSON
// leaves a key out. The values are then compared with null-valued keys removed from both, and
// the reference encoder is given the value its own decoder read from our TOON.
//
// Standard input: one case per line, `<JSON document>\t<TOON as a JSON string>`, where both
// were written by codec.zig from the same value. For each case, one line of output:
//
//   ok
//   decode-error\t<message>            the reference decoder rejects our TOON (strict mode)
//   decode-differs\t<JSON it decoded>  it decodes to a different value than our JSON
//   encode-differs\t<its TOON, as a JSON string>
//                                      it decodes to the same value, but the reference encoder
//                                      writes that value differently
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const [packageDir, delimiterName, indent, mode] = process.argv.slice(2);
const absentNull = mode === "absent-null";
const manifest = JSON.parse(readFileSync(join(packageDir, "package.json"), "utf8"));
const { encode, decode } = await import(pathToFileURL(join(packageDir, manifest.exports["."].default)));
const delimiter = { comma: ",", tab: "\t", pipe: "|" }[delimiterName];
const indentSize = Number(indent);

function sortKeys(_, v) {
  if (v === null || typeof v !== "object" || Array.isArray(v)) return v;
  return Object.fromEntries(Object.keys(v).sort().map((k) => [k, v[k]]));
}

function sortKeysDropNulls(_, v) {
  if (v === null || typeof v !== "object" || Array.isArray(v)) return v;
  return Object.fromEntries(Object.keys(v).sort().filter((k) => v[k] !== null).map((k) => [k, v[k]]));
}
const canonical = absentNull ? sortKeysDropNulls : sortKeys;

const out = [];
for (const line of readFileSync(0, "utf8").split("\n")) {
  if (line === "") continue;
  const tab = line.indexOf("\t");
  const value = JSON.parse(line.slice(0, tab));
  const toon = JSON.parse(line.slice(tab + 1));
  let decoded;
  try {
    decoded = decode(toon, { indentSize, strict: true });
  } catch (error) {
    out.push(`decode-error\t${String(error.message).replaceAll("\n", " ")}`);
    continue;
  }
  // Compared without regard to key order: a table gives every row its header's key order
  // (spec §2). Key order is still checked, by the byte comparison with the reference encoder.
  if (JSON.stringify(decoded, canonical) !== JSON.stringify(value, canonical)) {
    out.push(`decode-differs\t${JSON.stringify(decoded)}`);
    continue;
  }
  const reference = encode(absentNull ? decoded : value, { indentSize, delimiter });
  out.push(reference === toon ? "ok" : `encode-differs\t${JSON.stringify(reference)}`);
}
process.stdout.write(out.join("\n") + "\n");
console.error(`${manifest.name} ${manifest.version}`);
