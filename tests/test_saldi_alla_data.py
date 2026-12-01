#!/usr/bin/env python3
"""Saldi assoluti di Cassa e dei conti bancari a una data."""
from __future__ import annotations

import sys
import unittest
from datetime import date
from decimal import Decimal
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from main_app import (  # noqa: E402
    cassa_and_bank_absolute_balances_asof,
    saldi_alla_data_bounds,
)


def _db() -> dict:
    def rec(iso: str, account: str, amount: str) -> dict:
        return {
            "year": 2026,
            "date_iso": iso,
            "category_code": "1",
            "account_primary_code": account,
            "account_secondary_code": "",
            "amount_eur": amount,
            "is_cancelled": False,
            "source_folder": "APP",
            "source_file": "manual",
            "source_index": 1,
        }

    return {
        "years": [
            {
                "year": 2026,
                "accounts": [
                    {"code": "1", "name": "BancaA"},
                    {
                        "code": "2",
                        "name": "CartaX",
                        "credit_card": True,
                        "credit_card_reference_code": "1",
                    },
                    {"code": "3", "name": "BancaB"},
                    {"code": "4", "name": "Cassa"},
                    {"code": "5", "name": "VIRTUALE"},
                    {"code": "6", "name": "BancaChiusa", "frozen": True},
                    {"code": "7", "name": "BancaSpenta", "frozen": True},
                ],
                "categories": [{"code": "1", "name": "Varie"}],
                "records": [
                    rec("2026-01-15", "1", "100.00"),
                    rec("2026-08-01", "1", "40.00"),
                    rec("2026-02-01", "2", "-50.00"),
                    rec("2026-03-01", "4", "-20.00"),
                    rec("2026-02-01", "5", "-10.00"),
                    rec("2026-02-01", "6", "7.00"),
                    rec("2026-01-10", "7", "5.00"),
                    rec("2026-01-20", "7", "-5.00"),
                ],
            }
        ]
    }


class SaldiAllaDataTests(unittest.TestCase):
    def test_only_cassa_and_banks_up_to_the_date(self) -> None:
        rows = cassa_and_bank_absolute_balances_asof(_db(), "2026-06-30")
        self.assertIsNotNone(rows)
        assert rows is not None
        self.assertEqual(
            [(name, amt) for name, amt in rows],
            [
                ("BancaA", Decimal("100.00")),
                ("BancaB", Decimal("0")),
                ("Cassa", Decimal("-20.00")),
                ("BancaChiusa", Decimal("7.00")),
            ],
        )

    def test_frozen_account_is_listed_only_while_it_was_active(self) -> None:
        mid = cassa_and_bank_absolute_balances_asof(_db(), "2026-01-15")
        assert mid is not None
        names = [name for name, _amt in mid]
        self.assertIn("BancaSpenta", names)
        self.assertNotIn("BancaChiusa", names)
        spent = dict(mid)["BancaSpenta"]
        self.assertEqual(spent, Decimal("5.00"))
        later = cassa_and_bank_absolute_balances_asof(_db(), "2026-06-30")
        assert later is not None
        self.assertNotIn("BancaSpenta", [name for name, _amt in later])

    def test_later_date_includes_the_following_bank_movement(self) -> None:
        rows = cassa_and_bank_absolute_balances_asof(_db(), "2026-12-31")
        assert rows is not None
        self.assertEqual(rows[0], ("BancaA", Decimal("140.00")))

    def test_bounds_cover_the_year_and_a_future_record(self) -> None:
        db = _db()
        db["years"][0]["records"].append(
            {
                "year": 2026,
                "date_iso": "2027-02-01",
                "category_code": "1",
                "account_primary_code": "1",
                "account_secondary_code": "",
                "amount_eur": "1.00",
                "is_cancelled": False,
            }
        )
        lo, hi = saldi_alla_data_bounds(db)
        self.assertEqual(lo, date(2026, 1, 1))
        self.assertGreaterEqual(hi, date(2027, 2, 1))


if __name__ == "__main__":
    unittest.main()
