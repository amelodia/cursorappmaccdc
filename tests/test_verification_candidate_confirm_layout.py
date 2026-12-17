#!/usr/bin/env python3
"""Conferma verifica: l'elenco sessione resta in vista accanto ai candidati."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from main_app import (  # noqa: E402
    VER_SESSION_LIST_TREE_ROWS_DURING_CONFIRM,
    verification_candidate_confirm_tree_rows,
)


class TestVerificationCandidateConfirmLayout(unittest.TestCase):
    def test_session_list_keeps_rows_for_any_candidate_count(self) -> None:
        for n in (0, 1, 3, 20):
            cand_rows, session_rows = verification_candidate_confirm_tree_rows(n)
            self.assertGreaterEqual(session_rows, 5)
            self.assertEqual(session_rows, VER_SESSION_LIST_TREE_ROWS_DURING_CONFIRM)
            self.assertGreaterEqual(cand_rows, 3)
            self.assertLessEqual(cand_rows, 6)

    def test_many_candidates_scroll_instead_of_growing(self) -> None:
        few, _session = verification_candidate_confirm_tree_rows(1)
        many, session_many = verification_candidate_confirm_tree_rows(40)
        self.assertLessEqual(many, 6)
        self.assertGreaterEqual(many, few)
        self.assertEqual(session_many, VER_SESSION_LIST_TREE_ROWS_DURING_CONFIRM)


if __name__ == "__main__":
    unittest.main()
