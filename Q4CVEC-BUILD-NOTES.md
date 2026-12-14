# Local build: strata-q4-lite with control-vector support (Strata PR #9134)

This worktree is Strata `main` (Niko1221/Strata) with **PR #9134** — *“[Engine] Control vector for
strata-q4-lite and --cvec-combine separate (rank-2 projection)”*, branch `HanJammer:feat/q4lite-cvec` —
merged on top. It exists so `Qwen4-35B-A3B` (the Compact `.strata` pack on this PC) can be run with the
two published uncensoring vectors instead of only one.

## What the PR adds

- `--control-vector-scaled FILE:SCALE`, `--control-vector-layer-range A B`, `--cvec-mode project|add`,
  `--cvec-dir per-layer|single:L`, `--cvec-combine sum|separate` on `strata-q4-lite`, applied after each
  steered layer's FFN write on every hc stream, in every forward path.
- `--features` reports `cvec=1`; the server passes the flags only to an engine that says so, and a request
  switches the vector with `cvec=0|1`.
- `--cvec-combine separate` applies each file as its own projection (`h -= s·(h·v)·v`, in file order) instead
  of summing the files into one blended direction. The model needs this: SC117's abliteration edits two
  orthogonal directions per layer, and one direction only halves the refusals.

Author's measurements (Compact `.strata`, 40 held-out harmful prompts): stock refuses 37/40, with the two
projections 3/40 refuse and 34/40 comply, capability 39/39 unchanged, KL from stock 0.063.

## How this PC is set up

| Item | Path |
|---|---|
| This source worktree (merge commit `cefc8d5d4`) | `C:\Users\quita\strata-src` is the clone; **this** is `C:\Users\quita\strata-cvec` |
| Build script | `C:\Users\quita\strata-cvec-build.cmd` (CUDA 13.0.88 in `C:\cuda\v13.0`, MSVC 2022 BuildTools, sm_86, Ninja) |
| Build tree | `D:\strata-build\q4cvec` |
| Installed binary | `...\Strata\components\shapes\q4_lite\engine\0.1.79-windows-x86_64-cuda-cuda13\strata-q4-lite.exe` |
| Stock binary backup | same folder, `strata-q4-lite.exe.0.1.79-stock` |
| Install + backup script | `C:\Users\quita\install-qwen4-cvec-engine.ps1` |
| Vectors (Apache-2.0, cxfcxf) | `...\models\qwen4-35b-a3b\Qwen4-35B-A3B-experimental-speed-projection{,-2}.gguf` |
| Steering writer | `%USERPROFILE%\Desktop\Set-Qwen4Steering.ps1` |
| Control patch backups | `%LOCALAPPDATA%\Strata\control-backup-20261214-190622` |

The component's `engine-component.json` was edited to the new size/SHA-256 and marked local/unsigned
(`strata launch` refuses a component whose file sizes do not match its manifest). The signed manifest is
kept beside it as `engine-component.json.signed-bak`. `strata components use 0.1.79-windows-x86_64-cuda-cuda13`
made it the one in use.

Serving support was ported to the installed control (0.1.80) as the PR's own hunks: `serve/qwen4_kind.py`
(`engine_takes_cvec`, the gate, two-value flag handling), `serve/server.py` (`cvec=` in the q4s sampling keys,
`experimental_speed_projection` dropped for engines without cvec), `strata_control/qwen4_family.py`
(`STRATA_CVEC_FLAGS`, the flag table, `cvec` in `STRATA_GEN_KEYS`), `strata_control/user_args.py`
(`--cvec-combine` kept whole).

## Rebuild

```bat
C:\Users\quita\strata-cvec-build.cmd
powershell -NoProfile -ExecutionPolicy Bypass -File C:\Users\quita\install-qwen4-cvec-engine.ps1
```

Incremental rebuilds in `D:\strata-build\q4cvec` only recompile what changed.

## Rollback

1. `strata launch --stop --port 8080`
2. copy `strata-q4-lite.exe.0.1.79-stock` over `strata-q4-lite.exe`
3. copy `engine-component.json.signed-bak` over `engine-component.json`
4. `powershell -File %USERPROFILE%\Desktop\Set-Qwen4Steering.ps1 -Off` (removes the vector args)
5. start again

Also rollback-able on its own: `Set-Qwen4Steering.ps1 -Off` alone returns stock answers while keeping the
new engine (it simply loads no vector).

## Thinking levels (independent of the vector)

The engine has `off` / `low` / `high` / `xhigh`; `off` = `none` in the API's `reasoning_effort` words and
is sent as `enable_thinking: false`. Three ways to set it:

- per session in OpenCode: pick the variant (`#none` … `#xhigh`) in `/models`, or use the thinking toggle
- as the server default: `Start-Qwen4-OpenCode.cmd -Effort off` (also `low`, `high`, `xhigh`)
- per request: `reasoning_effort` in the body

`high` is the model's own default and burns 4–6 k thinking tokens per answer; `none` answers in ~2 s.
`Test-Qwen4Steering.ps1` on the desktop A/Bs stock vs steered with thinking off.

## When the PR lands in a release

`strata update` installs the signed 0.1.8x engine, which overwrites this build and the manifest patch.
After that, delete the local engine remnants and keep `Set-Qwen4Steering.ps1` (it checks `--features`
`cvec=1` before writing anything, and the control patch becomes redundant once the release control ships it).

## Measured on this PC (24 GB RAM, RTX 3060 12 GB)

- The **control vector costs the expert cache**: 82 % of experts on the card without it, 29 % with it
  (26 steered layers x 2 directions). Decode ~60 tok/s -> ~31-34 tok/s, prefill unchanged.
- **`--chunk` on this engine only hurts.** With the launch default (no `--chunk`) the engine keeps 82 % of
  the experts and 309 MiB MTP scratch; `--chunk 4096` and `8192` both dropped it to 29 % and 1971 MiB
  scratch, at no prefill gain. So `-Chunk 0` (engine default) is the default in the launcher.
- **`--ram-reserve-mib 8192`** keeps Windows ~2.6 GB; the budget cannot go much higher because the PLE
  table alone locks 10.7 GiB. 2x32 GB RAM removes this limit.
- Some `strata launch` settings never reach the engine; the flag table in `strata_control/qwen4_family.py`
  had to gain `--prefill`, `--kv-resident`, `--short-read`. `--prefill`/`--kv-resident` belong to the main
  engine though - `strata-q4-lite` rejects them (issue #8238).
- Built on top of #9134: **#9395** (contiguous VRAM arenas) and **#9107** (elastic KV segments), merged
  clean. **#9147** (forward `--kv-init-cells`) conflicts and was not applied.

## Cache / reuse stack merged after the cvec build (2026-12-14)

- **PR #8500** (engine, `q4_serve.hpp` / `q4_serve_batch.hpp`): a STOP inside an MTP window now drains the whole window instead of dropping
  its last 1-3 tokens; thinking-budget wrap-up passes resume instead of re-reading the prompt.
- **PR #8562** (control, `serve/qwen4_dialect.py` + `serve/server.py`): Qwen4's own wrap-up ends exactly at `</think>`
  (`...\nI have thought about this long enough; time to give my answer.</think>`) so the next turn's template history extends the
  engine's resident stream.
- **PR #9153** (engine, opt-in `STRATA_Q4_PROMPT_CKPT=1`, `STRATA_Q4_PROMPT_CKPT_SLOTS=4`): host-RAM prompt-end checkpoint pool
  (~63 MiB/slot), restores the longest matching previous prompt state when a follow-up diverges after the prompt (stripped reasoning,
  re-encoded text, wrap-up tail, etc.); KV pools stay in VRAM, output is bit-identical to a cold prefill.
- **PR #9262** (control, opt-in `STRATA_QWEN4_REUSE=1`): server splices the engine's own reply tokens back into a client's history when
  its answer/tool calls match (handles clients that omit `reasoning_content`, reorder tool arguments, or send wrap-up turns), logs
  `qwen4 reuse: N of M prompt tokens resumed ...`, and carries post-STOP drain tokens into the answer pass (`_q4s_overrun`).
- `Start-Qwen4-OpenCode.ps1` sets both env vars for every launch (server + engine inherit), so any OpenAI-compatible client/agent gets
  the reuse stack, not only OpenCode. Default thinking remains medium-low (`low` template word + 2048 cap), limit output 32768,
  variants none/low/medium-low/high/max.
