// Judges TOON written by codec.zig with the reference implementation, @toon-format/toon.
// examples/prove.py runs it; it is not meant to be run by hand.
//
//   node examples/toon_judge.mjs <package dir> <comma|tab|pipe> <indent>
//                                <strict|fill_cells|drop_null_columns> <0|1> <schema file>
//
// Independently projects each input JSON document using the published JSON Schema according
// to `tabular_nulls` and `omit_empty_slices`, using `@toon-format/toon`'s own encoder to test
// whether candidate rows form a table (§9.3) or keyed table (§9.5). Then verifies both:
//   1. `decode(toon)` equals `expected` (with nulls intact; key order ignored for decode), and
//   2. `encode(expected)` equals `toon` byte for byte.
//
// Standard input: one case per line, `<JSON document>\t<TOON as a JSON string>`, where both
// were written by codec.zig from the same value. For each case, one line of output:
//
//   ok\t<flags>
//   decode-error\t<message>            the reference decoder rejects our TOON (strict mode)
//   decode-differs\t<JSON it decoded>  it decodes to a different value than expected
//   encode-differs\t<its TOON, as a JSON string>
//                                      it decodes to expected, but the reference encoder
//                                      writes expected differently
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const [packageDir, delimiterName, indent, tabularNulls, omitEmptyArg, schemaPath] = process.argv.slice(2);
const omitEmpty = omitEmptyArg === "1";
const rootSchema = JSON.parse(readFileSync(schemaPath, "utf8"));
const manifest = JSON.parse(readFileSync(join(packageDir, "package.json"), "utf8"));
const { encode, decode } = await import(pathToFileURL(join(packageDir, manifest.exports["."].default)));
const delimiter = { comma: ",", tab: "\t", pipe: "|" }[delimiterName];
const indentSize = Number(indent);

function isPlainObj(v) {
  return v !== null && typeof v === "object" && !Array.isArray(v);
}

function resolveRef(s, root) {
  let cur = s;
  while (cur && cur.$ref) {
    const name = cur.$ref.slice(cur.$ref.lastIndexOf("/") + 1);
    cur = root.$defs[name];
  }
  return cur;
}

function isUnionSchema(schema, root) {
  const s = resolveRef(schema, root);
  if (!s || !s.anyOf) return false;
  // Unwrap nullable wrapper `anyOf: [inner, { type: "null" }]`
  const nonNull = s.anyOf.map((b) => resolveRef(b, root)).filter((b) => b.type !== "null");
  if (nonNull.length === 1 && nonNull[0].anyOf) {
    return isUnionSchema(nonNull[0], root);
  }
  if (nonNull.length < 1) return false;
  // Tagged union: every non-null branch is an object with a single-value enum discriminator property.
  return nonNull.every(
    (b) =>
      b.type === "object" &&
      b.properties &&
      Object.values(b.properties).some((p) => Array.isArray(p.enum) && p.enum.length === 1)
  );
}

function matchSchema(val, schema, root) {
  const s = resolveRef(schema, root);
  if (!s || !s.anyOf) return s;
  if (val === null) {
    return s.anyOf.map((b) => resolveRef(b, root)).find((b) => b.type === "null") || s;
  }
  // Flatten nested anyOf (e.g. optional union: anyOf[anyOf[arm1, arm2], null])
  const branches = [];
  const stack = [...s.anyOf];
  while (stack.length) {
    const b = resolveRef(stack.shift(), root);
    if (b.anyOf) stack.push(...b.anyOf);
    else if (b.type !== "null") branches.push(b);
  }
  if (Array.isArray(val)) {
    return branches.find((b) => b.type === "array") || branches[0];
  }
  if (isPlainObj(val)) {
    // Match tagged union arm by pinned single-value enum discriminator.
    for (const b of branches) {
      if (b.type !== "object" || !b.properties) continue;
      let matchedDisc = false;
      let mismatch = false;
      for (const [k, prop] of Object.entries(b.properties)) {
        if (Array.isArray(prop.enum) && prop.enum.length === 1) {
          if (val[k] === prop.enum[0]) matchedDisc = true;
          else mismatch = true;
        }
      }
      if (matchedDisc && !mismatch) return b;
    }
    return branches.find((b) => b.type === "object") || branches[0];
  }
  return branches[0] || s;
}

function stripEmptySlices(val, schema, root, stats) {
  const s = matchSchema(val, schema, root);
  if (Array.isArray(val)) {
    return val.map((el) => stripEmptySlices(el, s.items, root, stats));
  }
  if (isPlainObj(val)) {
    if (s.properties) {
      const out = {};
      for (const [k, v] of Object.entries(val)) {
        if (omitEmpty && Array.isArray(v) && v.length === 0) {
          stats.omittedSlices += 1;
          continue;
        }
        out[k] = stripEmptySlices(v, s.properties[k], root, stats);
      }
      return out;
    }
    if (s.additionalProperties) {
      const out = {};
      for (const [k, v] of Object.entries(val)) {
        out[k] = stripEmptySlices(v, s.additionalProperties, root, stats);
      }
      return out;
    }
  }
  return val;
}

function fillRow(val, origVal, schema, root) {
  if (!isPlainObj(val)) return val;
  const s = matchSchema(val, schema, root);
  if (s.properties) {
    const out = {};
    for (const k of Object.keys(s.properties)) {
      if (Object.prototype.hasOwnProperty.call(val, k)) {
        out[k] = fillRow(val[k], origVal ? origVal[k] : undefined, s.properties[k], root);
      } else if (omitEmpty && origVal && Array.isArray(origVal[k]) && origVal[k].length === 0) {
        // Omitted because empty slice — never fill with null.
      } else {
        out[k] = null;
      }
    }
    return out;
  }
  if (s.additionalProperties) {
    const out = {};
    for (const [k, v] of Object.entries(val)) {
      out[k] = fillRow(v, origVal ? origVal[k] : undefined, s.additionalProperties, root);
    }
    return out;
  }
  return val;
}

function lookupAt(val, schema, path, root) {
  if (path.length === 0) {
    if (val === undefined) return { kind: "absent" };
    if (val === null) return { kind: "null" };
    if (isPlainObj(val)) {
      if (isUnionSchema(schema, root)) return { kind: "other" };
      const s = matchSchema(val, schema, root);
      if (s && s.properties) return { kind: "plain_struct", val, schema: s };
      return { kind: "other" };
    }
    return { kind: "other" };
  }
  if (!isPlainObj(val)) return { kind: "absent" };
  const s = matchSchema(val, schema, root);
  const k = path[0];
  if (!Object.prototype.hasOwnProperty.call(val, k)) return { kind: "absent" };
  const childSchema = s.properties ? s.properties[k] : s.additionalProperties;
  return lookupAt(val[k], childSchema, path.slice(1), root);
}

function isColDropped(rows, schemas, path, root) {
  let sawOther = false;
  let sawPlainStruct = false;
  let sawNullOrAbsent = false;
  const structs = [];
  for (let i = 0; i < rows.length; i++) {
    const res = lookupAt(rows[i], schemas[i], path, root);
    if (res.kind === "other") {
      sawOther = true;
      break;
    } else if (res.kind === "plain_struct") {
      sawPlainStruct = true;
      structs.push(res);
    } else {
      sawNullOrAbsent = true;
    }
  }
  if (sawOther) return false;
  if (!sawPlainStruct) return true;
  if (sawNullOrAbsent) return false;
  // Every row has a non-null plain struct here: drop iff >= 1 key exists across rows and all drop.
  const childKeys = new Set();
  for (const st of structs) {
    for (const k of Object.keys(st.val)) childKeys.add(k);
  }
  if (childKeys.size === 0) return false;
  for (const ck of childKeys) {
    if (!isColDropped(rows, schemas, [...path, ck], root)) return false;
  }
  return true;
}

function pruneRow(val, schema, rows, schemas, path, root, stats) {
  if (!isPlainObj(val)) return val;
  const s = matchSchema(val, schema, root);
  if (s.properties) {
    const out = {};
    for (const [k, v] of Object.entries(val)) {
      const next = [...path, k];
      if (isColDropped(rows, schemas, next, root)) {
        stats.droppedCols += 1;
        continue;
      }
      out[k] = pruneRow(v, s.properties[k], rows, schemas, next, root, stats);
    }
    return out;
  }
  if (s.additionalProperties) {
    const out = {};
    for (const [k, v] of Object.entries(val)) {
      out[k] = pruneRow(v, s.additionalProperties, rows, schemas, [...path, k], root, stats);
    }
    return out;
  }
  return val;
}

function isReferenceTable(arr) {
  if (!Array.isArray(arr) || arr.length === 0) return false;
  const text = encode(arr, { indentSize: 2, delimiter: "," });
  return /^\[\d+\]\{/.test(text);
}

function isReferenceKeyedTable(obj) {
  if (!isPlainObj(obj) || Object.keys(obj).length < 2) return false;
  const text = encode(obj, { indentSize: 2, delimiter: "," });
  return /^\[\d+:\]\{/.test(text);
}

function applyTabularNulls(val, origVal, schema, root, inArrayItem, stats) {
  const s = matchSchema(val, schema, root);
  if (Array.isArray(val)) {
    if (!inArrayItem && val.length > 0 && val.every(isPlainObj)) {
      const itemSchema = s.items;
      const strictIsTable = isReferenceTable(val);
      if (tabularNulls === "strict") {
        if (strictIsTable) return val;
      } else {
        const filled = val.map((el, i) => fillRow(el, origVal ? origVal[i] : undefined, itemSchema, root));
        if (tabularNulls === "drop_null_columns") {
          const rowSchemas = filled.map(() => itemSchema);
          const dropStats = { droppedCols: 0 };
          const dropped = filled.map((el) => pruneRow(el, itemSchema, filled, rowSchemas, [], root, dropStats));
          if (isReferenceTable(dropped)) {
            if (!strictIsTable) stats.promotedTables += 1;
            if (dropStats.droppedCols > 0) stats.droppedTables += 1;
            return dropped;
          }
          if (isReferenceTable(filled)) {
            stats.dropFallbackFill += 1;
            if (!strictIsTable) stats.promotedTables += 1;
            return filled;
          }
        } else {
          if (isReferenceTable(filled)) {
            if (!strictIsTable) stats.promotedTables += 1;
            return filled;
          }
        }
        if (strictIsTable) {
          stats.fallbackStrict += 1;
          return val;
        }
      }
    }
    return val.map((el, i) => applyTabularNulls(el, origVal ? origVal[i] : undefined, s.items, root, true, stats));
  }

  if (isPlainObj(val)) {
    const entries = Object.entries(val);
    if (entries.length >= 2 && entries.every(([, v]) => isPlainObj(v))) {
      const strictIsKeyed = isReferenceKeyedTable(val);
      const entrySchemas = entries.map(([k]) => (s.properties ? s.properties[k] : s.additionalProperties));
      if (tabularNulls === "strict") {
        if (strictIsKeyed) return val;
      } else {
        const filledVals = entries.map(([k, v], i) => fillRow(v, origVal ? origVal[k] : undefined, entrySchemas[i], root));
        const filledObj = Object.fromEntries(entries.map(([k], i) => [k, filledVals[i]]));
        if (tabularNulls === "drop_null_columns") {
          const dropStats = { droppedCols: 0 };
          const droppedVals = filledVals.map((v, i) => pruneRow(v, entrySchemas[i], filledVals, entrySchemas, [], root, dropStats));
          const droppedObj = Object.fromEntries(entries.map(([k], i) => [k, droppedVals[i]]));
          if (isReferenceKeyedTable(droppedObj)) {
            if (!strictIsKeyed) stats.promotedKeyed += 1;
            if (dropStats.droppedCols > 0) stats.droppedTables += 1;
            return droppedObj;
          }
          if (isReferenceKeyedTable(filledObj)) {
            stats.dropFallbackFill += 1;
            if (!strictIsKeyed) stats.promotedKeyed += 1;
            return filledObj;
          }
        } else {
          if (isReferenceKeyedTable(filledObj)) {
            if (!strictIsKeyed) stats.promotedKeyed += 1;
            return filledObj;
          }
        }
        if (strictIsKeyed) {
          stats.fallbackStrict += 1;
          return val;
        }
      }
    }
    const out = {};
    for (const [k, v] of entries) {
      const childSchema = s.properties ? s.properties[k] : s.additionalProperties;
      out[k] = applyTabularNulls(v, origVal ? origVal[k] : undefined, childSchema, root, false, stats);
    }
    return out;
  }

  return val;
}

function sortKeys(_, v) {
  if (v === null || typeof v !== "object" || Array.isArray(v)) return v;
  return Object.fromEntries(Object.keys(v).sort().map((k) => [k, v[k]]));
}

const out = [];
for (const line of readFileSync(0, "utf8").split("\n")) {
  if (line === "") continue;
  const tab = line.indexOf("\t");
  const value = JSON.parse(line.slice(0, tab));
  const toon = JSON.parse(line.slice(tab + 1));
  const stats = {
    omittedSlices: 0,
    promotedTables: 0,
    promotedKeyed: 0,
    droppedTables: 0,
    dropFallbackFill: 0,
    fallbackStrict: 0,
  };
  const stripped = omitEmpty ? stripEmptySlices(value, rootSchema, rootSchema, stats) : value;
  const expected = applyTabularNulls(stripped, value, rootSchema, rootSchema, false, stats);

  let decoded;
  try {
    decoded = decode(toon, { indentSize, strict: true });
  } catch (error) {
    out.push(`decode-error\t${String(error.message).replaceAll("\n", " ")}`);
    continue;
  }
  // Compared with nulls intact and without regard to key order (checked below via reference encode).
  if (JSON.stringify(decoded, sortKeys) !== JSON.stringify(expected, sortKeys)) {
    out.push(`decode-differs\t${JSON.stringify(decoded)} (expected ${JSON.stringify(expected)})`);
    continue;
  }
  const reference = encode(expected, { indentSize, delimiter });
  if (reference === toon) {
    out.push(`ok\t${JSON.stringify(stats)}`);
  } else {
    out.push(`encode-differs\t${JSON.stringify(reference)}`);
  }
}
process.stdout.write(out.join("\n") + "\n");
console.error(`${manifest.name} ${manifest.version}`);
