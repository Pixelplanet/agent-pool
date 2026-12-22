# Provider catalog fixtures (tests/test.sh section 58)

Hand-written in the shapes of docs/PROVIDERS.md, served by `tests/fake-bin/fake-curl`:

- `openrouter-models.json`: OpenRouter's `GET /api/v1/models?supported_parameters=tools` shape
  (`data[]` with `pricing` per token as strings, `supported_parameters`, `endpoints`). It mixes
  entries the filter keeps (Messages endpoint + tools; `:free`; no `endpoints` field) with ones it
  drops (`:batch`, no tools, no `/api/v1/messages`, an id that is no model name), plus a
  prompt-size tier (`pricing.overrides`) and a per-request `web_search` price (both `tiered`), and a
  router entry with OpenRouter's variable-price sentinel `"-1"` (kept, but without prices).
  The exact layout of `endpoints` is not recorded in the plan; the parser accepts any strings in
  it that end in `/messages`.
- `anthropic-page{1,2,3}.json`: the Anthropic `GET /v1/models` shape over three pages
  (`has_more`, `first_id`, `last_id`; followed with `after_id=<last_id>`).
- `openai-models.json`: the OpenAI `GET /models` shape (ids only).

Key tests (section 59; the fake curl answers a route only for the key whose sha256 is in
its fourth column, 401 otherwise):
- `openrouter-key.json`: OpenRouter's `GET /api/v1/key` (Bearer) answer: `data.limit`/`data.usage`.
- `key-ok.json`: a 200 body of a definite key check (DeepSeek's `/user/balance` shape).
- `http200-code401.json`: z.ai's trap: HTTP 200 with a `{"code":401,...}` body (a rejected key).
