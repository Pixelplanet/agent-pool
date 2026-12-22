#!/usr/bin/env bash
# Re-captures the fixtures of this directory from a real Mistral Vibe 3.x against a local fake Mistral
# server (no Mistral key is needed: the key is the sentinel, the API is fake-mistral.py).
#
#   uv tool install mistral-vibe==3.2.7      # or UV_TOOL_DIR/UV_TOOL_BIN_DIR for a scratch install
#   VIBE_BIN=/path/to/vibe tests/fixtures/vibe/capture.sh OUTDIR
#
# It writes the Vibe config exactly as agentctl's vibe_config does (the function is taken from bin/agentctl, only
# the provider's api_base points at the fake), runs the scenarios, and leaves raw stdout/stderr/export.json
# per scenario in OUTDIR. Then copy what the README lists (the exports with their `config` block cut to
# active_model: it is the whole effective config, 30 KB each).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../../.." && pwd)"
OUT=${1:?usage: capture.sh OUTDIR}; VIBE=${VIBE_BIN:-vibe}; PORT=${PORT:-18080}
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
STATE="$OUT/fake-state"; mkdir -p "$STATE"
python3 "$HERE/fake-mistral.py" "$PORT" "$STATE" >/dev/null 2>&1 & FAKE=$!
trap 'kill $FAKE 2>/dev/null || true' EXIT
sleep 1
export NO_PROXY=127.0.0.1,localhost no_proxy=127.0.0.1,localhost
# agentctl's own vibe_config, with the provider pointed at the fake
VIBE_PRICES="mistral-5-flash=0.21,0.6,0,0.025 mistral-5-nano=0.105,0.3,0,0.0125"; VIBE_MODELS="mistral-5-flash mistral-5-nano"; VIBE_DEFAULT_MODEL=mistral-5-flash
RE_VIBE='^[A-Za-z0-9._:/@-]{1,120}$'
eval "$(sed -n '/^vibe_price_of() {/,/^}/p;/^vibe_config() {/,/^}/p' "$ROOT/bin/agentctl")"
mkcfg() { vibe_config "${1:-mistral-5-flash}" | sed "s|https://api.mistral.ai/v1|http://127.0.0.1:$PORT/v1|"; }
REPO="$OUT/repo"; mkdir -p "$REPO"; git -C "$REPO" init -q . 2>/dev/null || true
run() {   # NAME PROMPT [vibe args...]  (env: MODE=ok|401|429|500|slow, VIBE_HOME)
  local name=$1 prompt=$2; shift 2; local d="$OUT/$name"; rm -rf "$d"; mkdir -p "$d"
  echo "${MODE:-ok}" > "$STATE/mode"
  set +e
  printf '%s' "$prompt" | MISTRAL_API_KEY=proxy-managed VIBE_HOME="$VH" timeout 120 "$VIBE" -p --output streaming --trust --workdir "$REPO" \
    --agent auto-approve --output-dir "$d/out" "$@" > "$d/stdout.jsonl" 2> "$d/stderr.txt"; echo $? > "$d/rc"; set -e
  echo "$name: rc=$(cat "$d/rc") stdout=$(wc -l < "$d/stdout.jsonl") lines"
}
VH="$OUT/home"; rm -rf "$VH"; mkdir -p "$VH"; mkcfg > "$VH/config.toml"; echo "# job instructions" > "$VH/AGENTS.md"
run fresh "say hi" --model mistral-5-flash
SID=$(jq -r '.sessionId' "$OUT/fresh/stdout.jsonl" | head -1)
echo "$SID" > "$OUT/session-id"
cp "$VH/logs/session/unified/$SID/meta.json" "$OUT/fresh/session-meta.json"
run resume "again NOTOOL" --resume "$SID"
cp "$VH/logs/session/unified/$SID/meta.json" "$OUT/resume/session-meta.json"
run model-on-resume "x" --resume "$SID" --model mistral-5-flash
run thinking "say hi" --model mistral-5-flash --thinking high
run limit "say hi" --model mistral-5-flash --max-turns 1
run price-limit "say hi" --model mistral-5-flash --max-price 0.0001
MODE=401 run e401 "say hi" --model mistral-5-flash
MODE=429 VIBE_API_RETRY_MAX_ELAPSED_TIME=5 run e429 "say hi" --model mistral-5-flash
MODE=500 VIBE_API_RETRY_MAX_ELAPSED_TIME=5 run e500 "say hi" --model mistral-5-flash
echo 30 > "$STATE/slow"; MODE=slow run deadline "say hi" --model mistral-5-flash --time-limit 5
run nosession "x" --resume 00000000-0000-4000-8000-000000000000
unset MISTRAL_API_KEY
d="$OUT/nokey"; rm -rf "$d"; mkdir -p "$d"; set +e
printf 'x' | env -u MISTRAL_API_KEY VIBE_HOME="$VH" "$VIBE" -p --output streaming --trust --workdir "$REPO" --agent auto-approve --output-dir "$d/out" --model mistral-5-flash > "$d/stdout.jsonl" 2> "$d/stderr.txt"; echo $? > "$d/rc"; set -e
echo "nokey: rc=$(cat "$d/rc")"
echo "done: $OUT"
