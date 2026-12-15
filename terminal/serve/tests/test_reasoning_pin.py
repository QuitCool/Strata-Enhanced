"""Tests for Qwen4 mid-session reasoning-level pinning (serve/qwen4_dialect.py & serve/server.py)."""
from __future__ import annotations

import contextlib
import io
import os
import sys
import threading
import types
import unittest
from pathlib import Path
from unittest import mock

TERMINAL = Path(__file__).resolve().parents[2]
if str(TERMINAL) not in sys.path:
    sys.path.insert(0, str(TERMINAL))

from serve import qwen4_dialect as D
from serve import server as S


class _FakeTok:
    """Deterministic word/special-token tokenizer for integration tests (no external model files needed)."""

    SPECIALS = ("<|im_start|>", "<|im_end|>", "<think>", "</think>")

    def __init__(self):
        self._s2i: dict[str, int] = {}
        self._i2s: list[str] = []
        for sp in self.SPECIALS:
            self._intern(sp)

    def _intern(self, tok: str) -> int:
        idx = self._s2i.get(tok)
        if idx is None:
            idx = len(self._i2s)
            self._s2i[tok] = idx
            self._i2s.append(tok)
        return idx

    def _split(self, text: str) -> list[str]:
        out: list[str] = []
        i, n = 0, len(text)
        while i < n:
            matched = None
            for sp in self.SPECIALS:
                if text.startswith(sp, i):
                    matched = sp
                    break
            if matched is not None:
                out.append(matched)
                i += len(matched)
                continue
            if text[i] == "\n":
                out.append("\n")
                i += 1
                continue
            j = i
            while j < n and text[j] != "\n" and not any(text.startswith(sp, j) for sp in self.SPECIALS):
                if text[j] == " " and j > i:
                    break
                j += 1
            if j == i:
                j += 1
            out.append(text[i:j])
            i = j
        return out

    def encode(self, text: str, parse_special: bool = True, plain=()) -> list[int]:
        return [self._intern(t) for t in self._split(text)]

    def decode(self, ids: list[int]) -> str:
        return "".join(self._i2s[i] for i in ids)


class _FakeTemplate:
    def render(self, messages, tools=None, add_generation_prompt=True, **kwargs) -> str:
        eff = "off" if kwargs.get("enable_thinking") is False else kwargs.get("reasoning_effort", "high")
        sys_parts = [f"Reasoning effort is set to {eff}."]
        body_msgs = []
        for m in messages:
            if m["role"] == "system":
                sys_parts.append(m["content"])
            else:
                body_msgs.append(m)
        if tools:
            sys_parts.append("# Tools\n" + ",".join(t["name"] for t in tools))
        out = "<|im_start|>system\n" + "\n\n".join(sys_parts) + "<|im_end|>\n"
        for m in body_msgs:
            role = m["role"]
            content = m.get("content", "")
            if role == "assistant":
                rc = m.get("reasoning_content", "")
                out += f"<|im_start|>assistant\n<think>{rc}</think>{content}<|im_end|>\n"
            else:
                out += f"<|im_start|>{role}\n{content}<|im_end|>\n"
        if add_generation_prompt:
            out += "<|im_start|>assistant\n<think>" + ("</think>" if eff == "off" else "")
        return out


def _make_service(held_ids: list[int], tok: _FakeTok) -> tuple[S.Service, object]:
    svc = object.__new__(S.Service)
    proc = object()
    eng = types.SimpleNamespace(
        q4s_engine=True,
        batch=0,
        proc=proc,
        q4s_resident=(proc, list(held_ids)),
        q4s_recent=[],
        max_context=131072,
        info={},
    )
    svc.engine = eng
    svc.tok = tok
    svc.template = _FakeTemplate()
    svc.family = "qwen4"
    svc.hy4 = False
    svc.inkling = False
    svc.ling32 = False
    svc.q4s = True
    svc.effort_end = False
    svc.literals = ()
    svc.prompts = None
    svc.mcp = None
    svc.vision = None
    svc.embeddings = types.SimpleNamespace(path=None, keys=None, hy4=None, inkling=None, inkling_allow=0.0)
    svc.fit_max_tokens = True
    svc.stop_ids = ()
    svc.tool_call_recovery = True
    svc.parser_cls = None
    svc._last_stream = None
    return svc, eng


class TestPinReasoningLevelUnit(unittest.TestCase):
    def test_off_to_high_big_held_pins_and_preserves_tail(self):
        tail = "\n# Tools\nfoo<|im_end|>\n<|im_start|>user\nhi<|im_end|>\n<|im_start|>assistant\n<think>"
        held_text = "<|im_start|>system\nReasoning effort is set to off.\n" + tail
        new_text = "<|im_start|>system\nReasoning effort is set to high.\n" + tail + "more"
        res = D.pin_reasoning_level(new_text, held_text, held_tokens=81373)
        self.assertTrue(res.pinned)
        self.assertEqual(res.reason, "PINNED")
        self.assertEqual(res.requested, "high")
        self.assertEqual(res.held, "off")
        self.assertTrue(res.text.startswith("<|im_start|>system\nReasoning effort is set to off.\n"))
        self.assertEqual(res.text[len("<|im_start|>system\nReasoning effort is set to off.\n"):], tail + "more")

    def test_minimal_system_header_without_extra_text(self):
        held_text = "<|im_start|>system\nReasoning effort is set to off.<|im_end|>\n<|im_start|>user\nhi<|im_end|>\n"
        new_text = "<|im_start|>system\nReasoning effort is set to high.<|im_end|>\n<|im_start|>user\nhi<|im_end|>\n"
        res = D.pin_reasoning_level(new_text, held_text, held_tokens=5000)
        self.assertTrue(res.pinned)
        self.assertEqual(res.text, held_text)

    def test_same_level_not_pinned(self):
        text = "<|im_start|>system\nReasoning effort is set to high.\n\nSys<|im_end|>\n"
        res = D.pin_reasoning_level(text, text, held_tokens=10000)
        self.assertFalse(res.pinned)
        self.assertEqual(res.reason, "SAME_LEVEL")
        self.assertEqual(res.text, text)

    def test_short_held_not_pinned(self):
        held = "<|im_start|>system\nReasoning effort is set to off.\n\nSys<|im_end|>\n"
        new = "<|im_start|>system\nReasoning effort is set to high.\n\nSys<|im_end|>\n"
        res = D.pin_reasoning_level(new, held, held_tokens=4095, min_held=4096)
        self.assertFalse(res.pinned)
        self.assertEqual(res.reason, "SHORT_HELD")
        self.assertEqual(res.text, new)

    def test_header_missing_or_no_held(self):
        raw = "<|im_start|>system\nYou are a helpful assistant.<|im_end|>\n"
        q4 = "<|im_start|>system\nReasoning effort is set to high.\n\nSys<|im_end|>\n"
        self.assertEqual(D.pin_reasoning_level(q4, None, 0).reason, "NO_HELD")
        r1 = D.pin_reasoning_level(raw, q4, held_tokens=10000)
        self.assertFalse(r1.pinned)
        self.assertEqual(r1.reason, "NO_HEADER")
        self.assertEqual(r1.text, raw)
        r2 = D.pin_reasoning_level(q4, raw, held_tokens=10000)
        self.assertFalse(r2.pinned)
        self.assertEqual(r2.reason, "NO_HEADER")
        self.assertEqual(r2.text, q4)

    def test_disabled_not_pinned(self):
        held = "<|im_start|>system\nReasoning effort is set to off.\n\nSys<|im_end|>\n"
        new = "<|im_start|>system\nReasoning effort is set to high.\n\nSys<|im_end|>\n"
        res = D.pin_reasoning_level(new, held, held_tokens=50000, enabled=False)
        self.assertFalse(res.pinned)
        self.assertEqual(res.reason, "DISABLED")
        self.assertEqual(res.text, new)

    def test_other_system_diff_rejected_in_pure_function(self):
        held = "<|im_start|>system\nReasoning effort is set to off.\n\n# Tools\nread<|im_end|>\n"
        new = "<|im_start|>system\nReasoning effort is set to high.\n\n# Tools\nread,write<|im_end|>\n"
        res = D.pin_reasoning_level(new, held, held_tokens=10000)
        self.assertFalse(res.pinned)
        self.assertEqual(res.reason, "OTHER_DIFF")
        self.assertEqual(res.text, new)


class TestPinReasoningIntegration(unittest.TestCase):
    def _build_conversation(self, tok: _FakeTok, tpl: _FakeTemplate, n_filler: int = 5000,
                            tools=None, eff="off", reasoning=""):
        filler = " ".join(f"w{i}" for i in range(n_filler))
        msgs = [
            {"role": "system", "content": "Base instructions " + filler},
            {"role": "user", "content": "Hello"},
        ]
        kw = {"enable_thinking": False} if eff == "off" else {"reasoning_effort": eff}
        prompt_text = tpl.render(msgs, tools=tools, add_generation_prompt=True, **kw)
        reply_text = (f"{reasoning}</think>Hi there!<|im_end|>\n" if eff != "off" else "Hi there!<|im_end|>\n")
        held_ids = tok.encode(prompt_text + reply_text, parse_special=True)
        next_msgs = msgs + [
            {"role": "assistant", "content": "Hi there!"},
            {"role": "user", "content": "Follow up question"},
        ]
        return held_ids, next_msgs

    def test_off_to_high_extends_held_and_logs(self):
        tok = _FakeTok()
        tpl = _FakeTemplate()
        tools = [{"name": "read_file"}]
        held_ids, next_msgs = self._build_conversation(tok, tpl, n_filler=4500, tools=tools, eff="off")
        self.assertGreaterEqual(len(held_ids), 4096)
        svc, _ = _make_service(held_ids, tok)
        cancel = threading.Event()
        buf = io.StringIO()
        with mock.patch.dict(os.environ, {"STRATA_QWEN4_REUSE": "1", "STRATA_REASONING_PIN": "1"}):
            with contextlib.redirect_stdout(buf):
                ids, thinking, _ = svc.prepare(next_msgs, tools, {"reasoning_effort": "high"}, cancel=cancel)
        out = buf.getvalue()
        self.assertTrue(thinking)
        self.assertGreaterEqual(S.common_prefix(ids, held_ids), len(held_ids) - 1)
        diag = S.q4s_diag(cancel)
        self.assertIsNotNone(diag)
        self.assertIsNotNone(diag.pin)
        self.assertTrue(diag.pin.pinned)
        self.assertEqual(diag.pin.requested, "high")
        self.assertEqual(diag.pin.held, "off")
        self.assertIn("[strata] reasoning pinned: requested=high held=off", out)
        self.assertIn("pinned=True", out)

    def test_system_or_tool_diff_rejected_by_verification(self):
        """Tool list differs past the 32-token header preview: Step 2.2 verification must discard the pin."""
        tok = _FakeTok()
        tpl = _FakeTemplate()
        held_ids, next_msgs = self._build_conversation(tok, tpl, n_filler=4500, tools=[{"name": "tool_a"}], eff="off")
        svc, _ = _make_service(held_ids, tok)
        cancel = threading.Event()
        buf = io.StringIO()
        with mock.patch.dict(os.environ, {"STRATA_QWEN4_REUSE": "1", "STRATA_REASONING_PIN": "1"}):
            with contextlib.redirect_stdout(buf):
                ids, _, _ = svc.prepare(next_msgs, [{"name": "tool_a"}, {"name": "tool_b"}],
                                        {"reasoning_effort": "high"}, cancel=cancel)
        out = buf.getvalue()
        decoded_head = tok.decode(ids[:16])
        self.assertIn("Reasoning effort is set to high.", decoded_head)
        diag = S.q4s_diag(cancel)
        self.assertIsNotNone(diag)
        self.assertFalse(diag.pin.pinned)
        self.assertEqual(diag.pin.reason, "NOT_EXTENDING")
        self.assertIn("NOT_EXTENDING", out)
        self.assertIn("pinned=False", out)

    def test_env_disable_and_unpin_header(self):
        tok = _FakeTok()
        tpl = _FakeTemplate()
        held_ids, next_msgs = self._build_conversation(tok, tpl, n_filler=4500, eff="off")
        svc, _ = _make_service(held_ids, tok)

        # 1) STRATA_REASONING_PIN=0
        c1 = threading.Event()
        with mock.patch.dict(os.environ, {"STRATA_QWEN4_REUSE": "1", "STRATA_REASONING_PIN": "0"}):
            ids1, _, _ = svc.prepare(next_msgs, None, {"reasoning_effort": "high"}, cancel=c1)
        self.assertIn("Reasoning effort is set to high.", tok.decode(ids1[:16]))
        self.assertFalse(S.q4s_diag(c1).pin.pinned)
        self.assertEqual(S.q4s_diag(c1).pin.reason, "DISABLED")

        # 2) X-Strata-Reasoning-Unpin: 1 (carried on request-local cancel)
        c2 = threading.Event()
        c2._strata_reasoning_unpin = True
        with mock.patch.dict(os.environ, {"STRATA_QWEN4_REUSE": "1", "STRATA_REASONING_PIN": "1"}):
            ids2, _, _ = svc.prepare(next_msgs, None, {"reasoning_effort": "high"}, cancel=c2)
        self.assertIn("Reasoning effort is set to high.", tok.decode(ids2[:16]))
        self.assertFalse(S.q4s_diag(c2).pin.pinned)
        self.assertEqual(S.q4s_diag(c2).pin.reason, "DISABLED")

    def test_high_to_off_with_stripped_reasoning_pins_and_splices(self):
        """Held stream had high + reasoning; client switches to off and omits reasoning_content."""
        tok = _FakeTok()
        tpl = _FakeTemplate()
        held_ids, next_msgs = self._build_conversation(
            tok, tpl, n_filler=4500, eff="high", reasoning="deep thought step"
        )
        svc, _ = _make_service(held_ids, tok)
        cancel = threading.Event()
        with mock.patch.dict(os.environ, {"STRATA_QWEN4_REUSE": "1", "STRATA_REASONING_PIN": "1"}):
            ids, thinking, _ = svc.prepare(next_msgs, None, {"enable_thinking": False}, cancel=cancel)
        self.assertFalse(thinking)
        self.assertTrue(S.q4s_diag(cancel).pin.pinned)
        self.assertEqual(S.q4s_diag(cancel).pin.held, "high")
        self.assertEqual(S.q4s_diag(cancel).pin.requested, "off")
        self.assertGreaterEqual(S.common_prefix(ids, held_ids), len(held_ids) - 1)


if __name__ == "__main__":
    unittest.main()
