import io
import os
import sys
import threading
import time
import unittest
from contextlib import redirect_stdout
from types import SimpleNamespace

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))
import server  # noqa: E402


class FakeBatchEngine:
    """Minimal harness exposing Engine._q4s_route, _slot_prefix, _slot_agree, and _progress fields."""

    SIDE_REQUEST_MIN = server.StrataEngine.SIDE_REQUEST_MIN
    BRANCH_BOUNDARY_MIN = server.StrataEngine.BRANCH_BOUNDARY_MIN
    TURN_ID = server.StrataEngine.TURN_ID

    _slot_agree = server.StrataEngine._slot_agree
    _slot_prefix = server.StrataEngine._slot_prefix
    _q4s_route = server.StrataEngine._q4s_route

    def __init__(self, batch=2):
        self.batch = batch
        self.slot_cv = threading.Condition()
        self.slot_busy = [False] * batch
        self.slot_held = [[] for _ in range(batch)]
        self.slot_used = [0.0] * batch
        self.q4s_engine = True
        self.inkling_engine = False
        self.progress = None
        self.progress_ms = 0.0
        self.reused = 0
        self.progress_by_total = {}
        self.slot_progress = {}


class TestQ4SRouteAndProgress(unittest.TestCase):
    def test_routes_slot1_continuation_to_slot1(self):
        eng = FakeBatchEngine(batch=2)
        eng.slot_held[0] = list(range(100, 3100))
        eng.slot_held[1] = list(range(10000, 19692))
        prompt = list(range(10000, 19800))
        self.assertEqual(eng._q4s_route(prompt), 1)

    def test_routes_short_side_request_away_from_slot0_chat(self):
        eng = FakeBatchEngine(batch=2)
        eng.slot_held[0] = list(range(100, 7616))  # 7,516-token active chat
        eng.slot_held[1] = []
        title_prompt = list(range(50000, 50535))   # 535-token OpenCode title request
        self.assertEqual(eng._q4s_route(title_prompt), 1)

    def test_routes_slot0_continuation_to_solo(self):
        eng = FakeBatchEngine(batch=2)
        eng.slot_held[0] = list(range(100, 7616))
        eng.slot_held[1] = list(range(10000, 11000))
        prompt = list(range(100, 7800))
        self.assertEqual(eng._q4s_route(prompt), 0)

    def test_progress_does_not_mix_interleaved_slots(self):
        eng = FakeBatchEngine(batch=2)
        # Simulate two interleaved PP lines with slot= and start=
        eng.progress_by_total[66681] = (10114, 66681, 2000.0, 9602)
        eng.progress_by_total[15511] = (1024, 15511, 1000.0, 0)
        eng.progress = (1024, 15511)
        eng.reused = 0

        svc = SimpleNamespace(
            engine=eng,
            status_lock=threading.Lock(),
            status={"started": time.time() - 5.0, "first_token": None, "prompt_tokens": 66681},
        )
        buf = io.StringIO()
        with redirect_stdout(buf):
            server.Service._progress(svc, last_print=0.0, every=0.0)
        out = buf.getvalue()
        self.assertIn("512 / 57,079 new tokens", out)
        self.assertIn("reused 9,602 of 66,681", out)


if __name__ == "__main__":
    unittest.main()
