"""Il salvataggio del database non deve sostituire il file con una rinomina."""
from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

import main_app


class InplaceEncWriteTests(unittest.TestCase):
    def test_existing_enc_is_overwritten_in_place(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            folder = Path(td)
            target = folder / "conti_utente_abc.enc"
            target.write_bytes(b"aaa")
            inode = target.stat().st_ino

            main_app._atomic_write_bytes(target, b"bbbbbb")

            self.assertEqual(target.read_bytes(), b"bbbbbb")
            self.assertEqual(target.stat().st_ino, inode)
            self.assertEqual([p.name for p in folder.iterdir()], ["conti_utente_abc.enc"])

    def test_new_enc_is_created_without_a_tmp_in_the_data_folder(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            folder = Path(td)
            target = folder / "conti_utente_abc.enc"

            main_app._atomic_write_bytes(target, b"nuovo")

            self.assertEqual(target.read_bytes(), b"nuovo")
            self.assertEqual([p.name for p in folder.iterdir()], ["conti_utente_abc.enc"])


if __name__ == "__main__":
    unittest.main()
