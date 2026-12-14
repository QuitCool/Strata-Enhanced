# Strata-Enhanced

> **Customized version of Strata for my personal use case on an RTX 3060 12 GB GPU.**  
> Built around local **Qwen4-35B-A3B "Compact"** on Windows, real control-vector uncensoring, fast prompt prefix reuse, multi-version cache recovery, thinking-loop protection, live speed logging, and a one-click desktop launcher. The large model files are **not** in this repository; the two tiny steering GGUF vectors are included.

This repository is a snapshot of [Strata](https://github.com/Niko1221/Strata) with the changes below applied, plus the desktop scripts and OpenCode configuration used for my local setup. The engine source is modified and built locally for CUDA `sm_86`.

---

## Quick start (Windows + RTX 3060 12 GB)

1. Install Strata (Python control app) and download the **Qwen4-35B-A3B Compact** pack into `Documents\Strata\models\qwen4-35b-a3b\` using `scripts/Get-Qwen4Compact.ps1` (or Strata's own setup).
2. Build the enhanced engine (CUDA 13.0 + MSVC BuildTools):
   ```powershell
   scripts\strata-cvec-build.cmd
   ```
3. Install it into Strata and update the component manifest:
   ```powershell
   scripts\install-qwen4-cvec-engine.ps1
   ```
4. Copy the steering vectors from `steering-vectors/` into `Documents\Strata\models\qwen4-35b-a3b\`.
5. Copy the desktop scripts (or run them from `scripts\desktop\`) and double-click:
   ```text
   Start-Qwen4-OpenCode.cmd
   ```
   This checks/repairs the local engine and control patches, writes the steering/user args, starts Strata on `127.0.0.1:8080`, writes the OpenCode provider config, and keeps a live API log window open.
6. Any OpenCode config/agent reference copies are in `config\opencode\`.

### Use from other agents / projects

The model is a normal local OpenAI-compatible API — no OpenCode dependency:

```text
Base URL:  http://127.0.0.1:8080/v1
Model:     qwen4-35b-a3b-compact
```

- `POST /v1/chat/completions` (OpenAI style)
- `POST /v1/messages` (Anthropic style)
- `GET /v1/models`, `GET /status`

Per-request switches:
```json
{
  "model": "qwen4-35b-a3b-compact",
  "messages": [{"role": "user", "content": "Hello"}],
  "reasoning_effort": "none",
  "experimental_speed_projection": true
}
```

- `experimental_speed_projection: true` applies the two uncensoring control vectors (the "Uncensored" entry); `false` runs stock behavior.
- Thinking words: `off` / `none`, `low`, `high`, `xhigh` (aliases `medium`, `max` map appropriately). Default server effort from the launcher and the OpenCode model body is `none` (thinking off); a request can override it per call or with an OpenCode variant.
- The cache/reuse features are **server side** and enabled by the launcher through environment variables (`STRATA_QWEN4_REUSE=1`, `STRATA_Q4_PROMPT_CKPT=1`, `STRATA_Q4_PROMPT_CKPT_SLOTS=4`), so every client/agent gets them.

---

## What was changed and added

### 1. Engine (`engine/src/q4lite/`)

- **PR #9134 — control vectors on `strata-q4-lite`** (`q4_serve.hpp`, `q4_main.cpp`, `q4_cvec.hpp`, etc.)
  - `--control-vector-scaled FILE:SCALE`, `--control-vector-layer-range A B`, `--cvec-mode project|add`, `--cvec-dir per-layer|single:L`, `--cvec-combine sum|separate`.
  - Two orthogonal abliteration directions applied separately for Qwen4 Compact; `cvec=0|1` per request switches stock vs uncensored.
  - `--features` reports `cvec=1`.
- **PR #9395 — VRAM arenas** and **PR #9107 — elastic KV segment allocation** (merged on top; `--kv-init-cells 32768` works and pre-maps KV).
- **PR #8500 — MTP STOP window drain** (`q4_serve.hpp`, `q4_serve_batch.hpp`)
  - When a request is stopped inside an MTP speculative window (e.g. thinking budget reached), all tokens already in the engine state are sent to the client instead of dropping the tail. The follow-up pass now extends the resident stream and reuses it instead of re-reading the whole prompt.
- **PR #9153 — host-RAM prompt-end checkpoint pool** (`q4_engine.cu/.hpp`, `q4_mixers.hpp`, `q4_mixers_fn.cu`, `q4_serve.hpp`)
  - Enabled with `STRATA_Q4_PROMPT_CKPT=1`; `STRATA_Q4_PROMPT_CKPT_SLOTS=4` keeps up to 4 previous prompt-end recurrent/indexer snapshots (~63 MiB each in host RAM; KV stays in VRAM).
  - If a follow-up diverges after the prompt (stripped/trimmed reasoning, re-encoded text, changed assistant tail, branch after an earlier prompt), the longest matching checkpoint is restored and only the divergent suffix is read. Greedy output is bit-identical to a cold prefill.
- Engine build reports: `vision=1 mtp=1 loop=1 parallel=1 serve=1 dflash2=1 cvec=1 version=0.1.80`.

### 2. Control / server (`terminal/serve/`, `terminal/strata_control/`)

- **Cvec / engine flag support** (`strata_control/qwen4_family.py`, `strata_control/user_args.py`, `serve/qwen4_kind.py`, `serve/server.py`)
  - Passes the two control-vector arguments, layer range, cvec mode/dir/combine, and per-request `cvec=0|1` to `strata-q4-lite`.
  - Tracks `--chunk`, `--kv-init-cells`, `--ram-reserve-mib` through the launcher thresholds so they survive restarts.
- **PR #8562 — Qwen4 budget wrap-up keeps next-turn reuse** (`serve/qwen4_dialect.py`, `serve/server.py`)
  - Qwen4 uses its own wrap-up text ending exactly at `</think>` (no extra newlines), matching how the Qwen4 template renders history. This prevents the next turn from losing its cached prefix after a spent thinking budget.
- **PR #9262 — engine-token splice reuse** (`serve/qwen4_dialect.py`, `serve/server.py`, `serve/frontend.py`)
  - `STRATA_QWEN4_REUSE=1`: the server writes the engine's own reply tokens back into the client's history when the answer/tool calls match (ignoring whitespace, re-encoded text, tool argument order, missing `reasoning_content`, wrap-up turns, and moved scratchpad user turns).
  - Logs one line per request in the engine log, now with request-local diagnostics:
    `qwen4 reuse: N of M prompt tokens resumed, R read, K made; request=<id> splice=<applied|not_needed|skipped|refused|not_applicable> prompt=X->Y held=H turns=T reason=...`.
  - Carries post-STOP drain tokens into the answer pass (`_q4s_overrun`) so the wrap-up pass continues instead of re-reading.
  - `preserve_thinking` is passed through from OpenAI `chat_template_kwargs`.
- **Phase 0 cache instrumentation and stabilization** (`serve/server.py`)
  - Request-local `Q4SDiag` carried on each request's cancel event instead of a shared engine field, so concurrent preparations cannot overwrite each other's splice reason.
  - Every splice attempt is logged in the API log as applied / not_needed / skipped / refused with the reason and request id (`[strata] qwen4 splice: request=...`).
  - The engine's resident stream (`q4s_resident`) is published only when a request finishes (DONE), not when it starts reading; a request still in flight no longer misleads another request's splice check. Recently completed streams are kept as reconciliation candidates (`STRATA_Q4S_RECENT_STREAMS`, default 4) so a request prepared after an interleaved background request can still recover its own conversation's tokens.
  - `STRATA_Q4S_DUMP=<folder>` writes one JSON bundle per Qwen4 request (`ids`, `held`, `out`, `why`, splice outcome, request id) for diagnosing history divergence; keeps the newest `STRATA_Q4S_DUMP_KEEP` files (default 12). Dumps contain conversation contents; keep them local and remove them when done.
- **Thinking-loop recovery for Qwen4** (`serve/server.py`)
  - Enabled by default for Qwen4 (`reasoning_loop_recovery: "recover"`), with a short-window Qwen4 detector (8-gram repeats over recent text) in addition to Strata's standard detector.
  - When reasoning loops, it closes the thinking using the Qwen4 wrap-up (same prefix-preserving continuation as the budget wrap-up) and lets the model answer instead of burning to the cap.
- **Live prompt-read progress** (`serve/server.py`)
  - Server log lines now separate reused tokens from newly read tokens and show the real prefill rate and ETA:
    ```text
    [strata] prefill: 1,024 / 10,956 new tokens (reused 69,525 of 80,481 = 86.4%), 534 tok/s, ETA 19 s, 2 s so far
    ```
- **Cache-miss diagnostics** (`serve/server.py`)
  - On a Qwen4 prefix mismatch, logs `[strata] prefix diff: common=...` with decoded context around the divergence. Useful for diagnosing client history differences.
- **Desktop/package support** for the Windows 3060 setup (see scripts and notes).

### 3. Desktop scripts (`scripts/desktop/`)

| Script | Purpose |
|---|---|
| `Start-Qwen4-OpenCode.ps1` / `.cmd` | One-click launcher. Defaults: `Effort none` (thinking off), `Chunk 0`, `RamReserve 8192`, `KvInit 32768`. Sets cache env vars, runs repair/steering writers, starts Strata, writes OpenCode config/agent, shows live logs. |
| `Set-Qwen4Steering.ps1` | Writes the two control vectors, layer range 8–33, cvec mode/dir/combine, `--chunk`, `--kv-init-cells` into the model and launch configs. Also has `-Off` to disable steering. |
| `Repair-Qwen4Engine.ps1` | Restores the locally built cvec engine, updates the Strata component manifest, and restores the patched control files if a Strata update overwrites them. |
| `Watch-Qwen4Logs.ps1` / `.cmd` | Standalone live API/engine log window with free-RAM/status heartbeat. |
| `Test-Qwen4Steering.ps1` | A/B prompt harness comparing stock vs steered responses. |
| `Bench-Qwen4Prefill.ps1` | Prefill/decode benchmark helper. |
| `Get-Qwen4Compact.ps1` | Downloads/prepares the Qwen4-35B-A3B Compact model pack. |

### 4. Build / install scripts (`scripts/`)

| Script | Purpose |
|---|---|
| `strata-cvec-build.cmd` | Configures and builds `strata-q4-lite.exe` with CUDA (`sm_86`), MTP, cvec and the checkpoint pool. |
| `install-qwen4-cvec-engine.ps1` | Stops the model, backs up the stock engine once, installs the new build + `cudart64_13.dll`, verifies `cvec=1`. |
| `get-cuda-redist.ps1` | Helper to fetch the CUDA redistributable bits needed for the build. |

### 5. Steering vectors (`steering-vectors/`)

The two tiny uncensoring projection GGUFs are included (they are only ~214 KB each):

- `Qwen4-35B-A3B-experimental-speed-projection.gguf`
- `Qwen4-35B-A3B-experimental-speed-projection-2.gguf`
- `Qwen4-35B-A3B-experimental-speed-projection.json`

Copy them into `Documents\Strata\models\qwen4-35b-a3b\` next to the model pack. The large model files (`Compact.strata` ~10.7 GB, `PLE-Q4.gguf` ~10.7 GB, `MTP.strata` ~358 MB, `Vision.strata` ~852 MB) are **not** included.

### 6. Config (`config/opencode/`)

- `opencode.jsonc` — provider entries for `strata/qwen4-35b` (stock) and `strata/qwen4-35b-uncensored` (cvec on), with:
  - default body `reasoning_effort: none` (thinking off, no budget); a request or variant can still choose thinking
  - variants: `none` (**default**, off), `low` (1024 cap), `medium-low` (2048 cap), `high` (4096 cap), `max` (`xhigh`, 8192 cap)
  - context `131072`, output `32768`
- `agents/uncensored.md` — primary agent prompt for the local uncensored security-research assistant.

### 7. Notes (`Q4CVEC-BUILD-NOTES.md`)

Detailed build notes, paths, merged-PR list and cache/reuse stack documentation.

---

## Default runtime configuration

| Setting | Value |
|---|---|
| Model | `Qwen4-35B-A3B-Compact.strata` + `PLE-Q4.gguf` |
| MTP | `--mtp Qwen4-35B-A3B-MTP.strata --spec 2` |
| KV | `--kv int8 --kv-init-cells 32768` (0.35 GiB pre-mapped) |
| RAM | `--ram-reserve-mib 8192` (PLE table locks ~10.7 GiB) |
| VRAM | `--vram-reserve 1536` (~79–80 % experts on card) |
| Chunk | **no `--chunk`** (4096/8192 cuts experts to ~30 % and drops decode to ~11 tok/s) |
| Steering | two vectors, layers 8–33, `--cvec-mode project --cvec-dir per-layer --cvec-combine separate` |
| Default effort | `none` (thinking off) on server and OpenCode default body; explicit per-request / per-variant overrides still work |
| Output max | 32768 tokens |
| Context | 131072 tokens |
| Max output note | Strata reserves answer room automatically for thinking caps |
| Cache env | `STRATA_QWEN4_REUSE=1`, `STRATA_Q4_PROMPT_CKPT=1`, `STRATA_Q4_PROMPT_CKPT_SLOTS=4` |
| Diagnostics env (optional) | `STRATA_Q4S_RECENT_STREAMS=4`, `STRATA_Q4S_DUMP=<folder>` (+ `STRATA_Q4S_DUMP_KEEP=12`) |

Measured on the RTX 3060 12 GB build: ~52–60 tok/s decode, ~500–650 tok/s prompt read, ~79 % experts in VRAM, ~2.2–2.5 GB free RAM while loaded with `--ram-reserve-mib 8192`. The machine's 24 GB RAM (PLE table ~10.7 GiB locked) is the binding constraint; 2×32 GB is the planned upgrade.

## Cache / speed behavior to know

- Exact prefix reuse works between ordinary turns at the same model/effort: ~47–66 k prompt tokens can be reused in milliseconds/seconds instead of a full prefill.
- On thinking-budget wrap-up, the wrap-up pass now continues from the engine's state (no full re-read) and the next turn reuses the wrapped-up reply.
- If an agent/client strips `reasoning_content`, reorders tool arguments, or slightly alters reply text, the server puts the engine's own reply tokens back (`STRATA_QWEN4_REUSE`). Each request logs whether the splice was applied, not needed, skipped or refused and why (`qwen4 splice:` lines).
- Requests prepared while another request is still running now check the last completed stream rather than the in-flight prompt, and recently completed streams (default 4) are tried as reconciliation candidates. This fixes a race where an interleaved summary/background turn made the next foreground turn look unspliceable and forced a full re-read.
- Up to 4 previous prompt-end snapshots (`STRATA_Q4_PROMPT_CKPT`) restore prefixes when a follow-up branches after a prompt; change `STRATA_Q4_PROMPT_CKPT_SLOTS` (1-8) to trade ~63 MiB RAM per slot.
- What still cannot be reused without a newer engine change: a prompt that differs **inside** the current user/tool turn before any checkpoint or reply boundary (e.g. compacted history before the last prompt), or prompts with images (reuse disabled for pictures). Restoring an older checkpoint also discards later checkpoints (the saved state depends on VRAM KV beyond the restored position), so a background turn can still cost some foreground checkpoint capacity.
- Changing thinking level or switching stock ↔ uncensored changes the prompt header / vector mode, so it starts a fresh read; keep one level/model per conversation for maximum cache hits.

## Credit

Base project: [Niko1221/Strata](https://github.com/Niko1221/Strata).  
Merged / ported upstream PRs: #9134, #9395, #9107, #8500, #8562, #9153, #9262.  
Customized desktop integration, defaults, configs and notes for the RTX 3060 Qwen4-35B-A3B local setup.
