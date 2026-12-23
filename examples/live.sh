#!/bin/sh
# Live example: prove that a real model accepts our schemas and that its replies decode.
#
#   examples/live.sh <codex|claude|gemini> <path to codec-example>
#   zig build example-live-codex
#   zig build example-live-claude
#   zig build example-live-gemini
#
# For each portable example type this writes the schema with `codec-example schema`, asks the
# model for a value under that schema, then feeds the reply to `codec-example convert`. It fails
# if the provider rejects a schema or a reply does not decode into the Zig type.
#
# codex:  sends the schema as an OpenAI strict structured-output schema. Also sends the two
#         schemas OpenAI accepts and Anthropic does not: the recursive tree and the order
#         schema with constraint keywords.
# claude: sends the schema through the Claude Code CLI. This proves that Claude's reply
#         decodes. It does not prove that the Anthropic API's strict mode accepts the schema.
# gemini: sends the schema through the Antigravity CLI (agy). Same limit as claude.
#
# Needs the provider's CLI, signed in. It spends a few model calls, so CI does not run it.
set -eu

provider=${1:?usage: live.sh <codex|claude|gemini> <path to codec-example>}
example=${2:?usage: live.sh <codex|claude|gemini> <path to codec-example>}
case $example in /*) ;; *) example=$PWD/$example ;; esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

prompt_for() {
    case $1 in
        review)  echo "Review this Zig function and answer in the output schema. Include at least one finding with a suggestion and one without: fn add(a: u8, b: u8) u8 { return a + b; }" ;;
        drawing) echo "Answer in the output schema: a drawing named 'sign' whose shape is a label reading STOP, with a rect outline 6 wide and 4 high." ;;
        tree)    echo "Answer in the output schema: a tree named 'src' with children 'cli' and 'lib', where 'lib' has one child 'json'." ;;
        order)   echo "Answer in the output schema: order 1001 for 3 of sku TEA-1 at 4.50 each, in a 30 x 20 x 10 cm box, paid by invoice due in 30 days, with a short gift note." ;;
    esac
}

ask() {
    # ask <schema file> <reply file> <prompt>
    case $provider in
        codex)
            codex exec --skip-git-repo-check --sandbox read-only \
                --output-schema "$1" -o "$2" "$3 Do not run any commands." </dev/null >codex.log 2>&1 || {
                cat codex.log >&2
                return 1
            }
            ;;
        claude)
            claude -p --output-format json --json-schema "$(cat "$1")" "$3" </dev/null >claude.json
            jq -er .result claude.json >"$2"
            ;;
        gemini)
            agy -p "$3" --json-schema "$1" --output-format json </dev/null >agy.json || {
                cat agy.json >&2
                return 1
            }
            jq -er .response agy.json >"$2"
            ;;
        *)
            echo "unknown provider: $provider" >&2
            exit 2
            ;;
    esac
}

# Each entry is a type, optionally followed by ":--keywords" to send the keyword schema.
entries="review drawing order"
[ "$provider" = codex ] && entries="$entries tree order:--keywords"

count=0
for entry in $entries; do
    type=${entry%%:*}
    flag=
    case $entry in *:*) flag=${entry#*:} ;; esac
    "$example" schema "$type" $flag >"$type.schema.json"
    ask "$type.schema.json" "$type.reply.json" "$(prompt_for "$type")"
    printf '%s %s reply from %s:\n  ' "$type" "$flag" "$provider"
    "$example" convert "$type" "$type.reply.json"
    count=$((count + 1))
done
echo "ok: all $count replies from $provider decoded"
