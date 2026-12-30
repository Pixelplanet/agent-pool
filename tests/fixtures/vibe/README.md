NOTE: models-api.json is HAND-WRITTEN in the shape of GET https://api.mistral.ai/v1/models (OpenAI-like {data:[{id,capabilities...}]});
no key was available to capture a real one.

Everything else is REAL output of mistral-vibe 3.2.7 (`vibe -p --output streaming --trust --agent auto-approve
--output-dir DIR`, the flags agentctl passes), captured against a local fake Mistral-compatible HTTP server
(fake-mistral.py: no Mistral key exists in the sandbox that built the harness), with the exact config agentctl writes
(`vibe_config` is taken from bin/agentctl by capture.sh; only api_base points at the fake). The same scenarios on 3.2.4
(the version in the discontinued docker.io/sbx/vibe-image template) gave identical stdout, stderr, exit codes and
export.json fields. So did 3.2.10 (compared on 2026-12-30), so the fixtures were not captured again. What the fake server says (the 429/500 bodies, token numbers: 1000 + 500 per message in the
conversation, half of them cached) is NOT what Mistral says; what Vibe prints around it is Vibe's.

Re-capture (needs `uv tool install mistral-vibe==X`; ~1 min):
    VIBE_BIN=/path/to/vibe tests/fixtures/vibe/capture.sh /tmp/out
then copy per scenario: stdout.jsonl -> stream-*.jsonl, stderr.txt -> stderr-*.txt, out/export.json -> export-*.json
with `jq '.config |= (if . == null then null else {active_model: .active_model} end)'` (the real export's `config` is the
whole effective config, 30 KB; agentctl reads only active_model), session-meta.json's .token_usage -> tokens-*.json.

- stream-fresh.jsonl     a first run that calls one tool (bash) and answers: user entry (source turn_start), effect, assistant
- stream-resume.jsonl    `--resume SESSION`: ONLY this turn's entries (user, assistant). 3.x does not replay the earlier
                         history (2.25.5 did), the entries carry the same sessionId
- stream-limit.jsonl + stderr-limit.txt    `--max-turns 1` reached: exit 3, stderr `Stopped: turn_limit`, no assistant entry
- stream-user-only.jsonl what stdout holds when the model call fails (only the user entry); stream-deadline.jsonl likewise
- stderr-401.txt (exit 1), stderr-429.txt and stderr-500.txt (exit 2; for a 429 Vibe retried for api_retry_max_elapsed_time
  first: 300 s by default, 5 s here), stderr-nokey.txt (no MISTRAL_API_KEY, exit 1), stderr-nosession.txt (`--resume` of an
  unknown session, exit 1), stderr-model-on-resume.txt (`--model` with `--resume`, exit 1; `--thinking` is refused the same
  way), stderr-deadline.txt (`--time-limit` reached: exit 3, `Stopped: deadline`)
- export-*.json          export.json of the run (--output-dir): outcome (finished, turn_limit, price_limit, deadline,
                         infrastructure_failure, config_error, usage_error), stop_reason, error {message, code:
                         invalid_api_key | rate_limit | backend_error}, usage/cost_usd/steps of THIS run only (the resume's
                         usage is not cumulative), vibe_version, limits; exit_code is the process exit code
- tokens-fresh.json / tokens-resume.json   `.token_usage` of the session's meta.json
  ($VIBE_HOME/logs/session/unified/SESSION/meta.json) after the first run and after the resume: RUNNING totals
  (input_tokens includes cached_input_tokens): the fallback when a run left no export.json (SIGKILL)
