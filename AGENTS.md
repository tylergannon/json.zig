# Agent charter

Rules for any coding agent working in this repository. `CLAUDE.md` imports this file.

## Prove it with an example

A feature or fix is not done until a runnable example shows it working on real input.

- **Examples are the proof; unit tests are not.** Tests in `tests/` and `src/` guard against
  regressions. A passing test only shows the code does what the test's author expected. Do not
  cite tests, or the number of tests, as evidence that something works.
- **Every user-visible behaviour has a case in `examples/`.** If you add or change what the
  codec accepts, rejects, encodes (as JSON or as TOON), or writes as schema, add or update a
  case that shows it, and
  run `zig build examples`.
- **Read an output before you record it.** The files in `examples/cases` are what a user should
  see. Check each new or changed output against its input by eye. Never regenerate recorded
  outputs just to make a failing check pass; a difference is a behaviour change to explain.
- **Correctness is judged by something we did not write.** `zig build prove` checks the encoder,
  decoder and schema against a third-party JSON Schema validator, Python's JSON parser and
  JSONTestSuite, and the TOON encoder against the reference TOON implementation. Run it after
  any change to `src/`. A disagreement is a bug in the library or a deliberate difference; a
  deliberate one gets a named rule in `KNOWN` (or `TOON_KNOWN`) in `examples/prove.py` with
  its reason, and a line in the README. Never widen a rule to hide a disagreement.
- **Prove the prover.** When you add a check, break the library on purpose once and confirm the
  check fails.
- **A claim about a model provider needs a live run.** "OpenAI accepts this schema" is proven by
  `zig build example-live-codex`, not by reading documentation. If you could not run a provider,
  say so in plain words.
- **Report what you ran.** Name the example commands you ran and what they printed. State what
  you did not run.

## Pull requests

No workflow runs the tests on a push or a pull request. The gate is the proof in the pull
request, and you are responsible for it.

Before you open a pull request, run these here and put the result in its description:

1. **Tests.** Run `zig build check` and say plainly that it passed. If it did not, the pull
   request is not ready.
2. **Proof.** Under a `## Proof` heading, give each command you ran and what it actually
   printed, pasted, not paraphrased. Trim long output, but keep the lines that carry the result.
   - Always: `zig build examples`, plus `zig build example -- ...` output for the behaviour you
     added or changed, shown next to its input.
   - If you touched `src/`: the summary lines of `zig build prove`.
   - If you changed schema output: `zig build example-live-codex`, and the other live steps you
     can run.
3. **What you did not run**, and why.

A pull request with a test claim and no proof is not ready to merge. Neither is one whose proof
is a test count.

`.github/workflows/ci.yml` still exists as a manual run of the test suites on Linux and macOS.
Use it when a change might behave differently on another platform; it is not required.

## The examples

`examples/cli.zig` is a small CLI over the public API, built as `codec-example`:

| Command | What it shows |
| --- | --- |
| `schema <type>` | Zig type to JSON Schema |
| `check <type> [file]` | Validation: `ok`, or the reason, byte offset and path |
| `convert <type> [file]` | JSON to Zig value to canonical JSON |
| `toon <type> [file]` | JSON to Zig value to TOON |

```sh
zig build example -- convert order examples/cases/order.json   # run one command
zig build examples                                              # run every case and compare outputs
zig build prove                                                 # judge the codec against independent tools
zig build example-live-codex                                    # real model: schema accepted, reply decodes
zig build example-live-claude
zig build example-live-gemini
```

`zig build test` and `zig build check` include `zig build examples`. `zig build prove` needs
`uv`, Node with `npm`, and, the first time, network access. The live steps call a provider CLI.
Run `prove` after any change to `src/`, and the live steps when a change touches schema output.

What the live steps do and do not show:

| Step | Shows | Does not show |
| --- | --- | --- |
| `example-live-codex` | OpenAI strict mode accepts the schemas; replies decode | |
| `example-live-claude` | Claude's replies decode | That the Anthropic API's strict mode accepts the schemas. That needs a direct API call with a key. |
| `example-live-gemini` | Gemini's replies decode | The same for Gemini's API. |

## Adding a case

1. Put the type in `examples/types.zig` and list it in `all`, or reuse an existing type.
2. Add the input to `examples/cases`:
   - a value that fits: `<type>.json`, with `<type>.canonical.json`, `<type>.schema.json` and
     `<type>.toon`;
   - another input or option for TOON: any `.json` input with a `.toon` output, listed in
     `example_toon_cases`;
   - a value that must be rejected: `<type>.<what-is-wrong>.json` with a matching `.error.txt`.
3. List it in `example_types`, `example_toon_cases` or `example_rejections` in `build.zig`.
4. Produce the output with `zig build example -- ...`, read it, then save it.
5. If the type is meant to work with every provider, add it to the loop in `examples/live.sh`
   and run the live steps.
