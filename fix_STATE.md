# fix_STATE.md — Branch: `fix-reasoning-cache`

## Step 1: Discovery (Completed)

1. **Repo paths**
   - Server: `terminal/serve/server.py`
   - Qwen4 dialect: `terminal/serve/qwen4_dialect.py`
   - Engine (untouched): `engine/src/q4lite/q4_serve.hpp`
   - Qwen4 template: `terminal/tests/data/qwen4/chat_template.jinja`

2. **Where `"Reasoning effort is set to"` is produced & legal levels**
   - `terminal/serve/qwen4_dialect.py:21-22`: `SIGNATURE = "Reasoning effort is set to"`, legal Qwen4 template levels `EFFORTS = ("xhigh", "high", "low", "off")`.
   - `terminal/serve/qwen4_dialect.py:33-34`: client aliases in `EFFORT` map `none`/`off`/`minimal`/`disabled`/`false` -> `None` (`enable_thinking=False`, template renders `off`), `low` -> `low`, `medium`/`high` -> `high`, `xhigh`/`max`/`maximum` -> `xhigh`.
   - Header forms: `<|im_start|>system\nReasoning effort is set to <level>.\n...` (with system text/tools) and `<|im_start|>system\nReasoning effort is set to <level>.<|im_end|>\n` (minimal system turn).

3. **Prompt text & held stream points**
   - `Service.render_prompt` (`terminal/serve/server.py:6211-6221`) renders Qwen4 prompt text before tokenization.
   - `Service.encode_prompt` (`terminal/serve/server.py:6247-6261`) splits into `mark_think_literals` -> `render_prompt` -> `_tokenize_rendered` (pinning runs before `unmark_think_literals` so `plain` spans stay exact).
   - Held stream comes from `engine.q4s_resident` / `engine.q4s_recent` (single-request) or `engine._slot_streams()` (batch); first 32 tokens decoded for header check.
   - Per-request diagnostics live on `Q4SDiag` (`cancel._strata_q4s_diag`); HTTP header `X-Strata-Reasoning-Unpin` read in `Handler._watch_client(cancel)`.

## Step 2: Implementation (Completed)
- Added `_REASON_RE`, `PinResult`, and pure `pin_reasoning_level()` to `terminal/serve/qwen4_dialect.py`.
- Added `REASONING_PIN_MIN_HELD = 4096` and `reasoning_pin_on()` (`STRATA_REASONING_PIN`, default `1`) to `terminal/serve/server.py`.
- Added `pin` slot to `Q4SDiag`.
- Added `Service._q4s_held_streams()` and `Service._q4s_pin_prompt()` with full token-level + splice extension verification before committing; discards pin (`NOT_EXTENDING`) if verification fails.
- Wired `_q4s_pin_prompt()` into `Service.prepare()` before `_q4s_resume_ids()` (Qwen4 + `q4s_engine` + `qwen4_reuse_on()` + no images).
- Added `pinned=<bool>` to `qwen4 splice:` log line and `[strata] reasoning pinned:` / skip / refusal log lines.
- Added `X-Strata-Reasoning-Unpin` header parsing in `Handler._watch_client()`.

## Step 3: Tests (Completed)
- Created `terminal/serve/tests/test_reasoning_pin.py` (11 unit + integration tests).
- Verified 31/31 tests pass (`test_reasoning_pin.py`, `test_qwen4_dialect.py`, `test_qwen4_render.py`).
- Live check pending on user's Windows RTX 3060 host (close OpenCode first).
