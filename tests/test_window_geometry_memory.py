"""La finestra principale ricorda una dimensione reale e scarta quelle minime."""
from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

import main_app


class WindowGeometryMemoryTests(unittest.TestCase):
    def test_tiny_geometry_is_rejected(self) -> None:
        self.assertIsNone(main_app.clamp_saved_window_geometry(200, 120, 0, 0, 1440, 900))

    def test_saved_geometry_is_kept_on_screen(self) -> None:
        self.assertEqual(
            main_app.clamp_saved_window_geometry(1100, 700, 40, 30, 1440, 900),
            (1100, 700, 40, 30),
        )

    def test_offscreen_geometry_is_recentered(self) -> None:
        w, h, x, y = main_app.clamp_saved_window_geometry(1000, 600, 4000, 20, 1440, 900)
        self.assertEqual((w, h), (1000, 600))
        self.assertGreaterEqual(x, 0)
        self.assertLess(x, 1440)
        self.assertGreaterEqual(y, 0)
        self.assertLess(y, 900)

    def test_roundtrip_skips_tiny_and_keeps_real_size(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "window_geometry.json"
            original = main_app.window_geometry_path
            main_app.window_geometry_path = lambda: path
            try:
                main_app.write_saved_window_geometry(180, 90, 0, 0, 1440, 900)
                self.assertFalse(path.is_file())
                main_app.write_saved_window_geometry(1280, 800, 10, 20, 1440, 900)
                saved = json.loads(path.read_text(encoding="utf-8"))
                self.assertEqual(saved, {"w": 1280, "h": 800, "x": 10, "y": 20})
                self.assertEqual(main_app.read_saved_window_geometry(1440, 900), (1280, 800, 10, 20))
            finally:
                main_app.window_geometry_path = original


if __name__ == "__main__":
    unittest.main()
