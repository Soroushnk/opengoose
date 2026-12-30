import importlib.util
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("opengoose_pty", ROOT / "bin" / "opengoose-pty.py")
opengoose_pty = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(opengoose_pty)

Translator = opengoose_pty.Translator
ScreenGrid = opengoose_pty.ScreenGrid
ENTER_SEQ = opengoose_pty.ENTER_SEQ


class TestTranslator(unittest.TestCase):
    def test_cr_becomes_kitty_enter(self):
        tr = Translator()
        self.assertEqual(tr.feed(b"a\rb"), b"a" + ENTER_SEQ + b"b")

    def test_paste_content_is_untouched(self):
        tr = Translator()
        data = b"\x1b[200~hello\rworld\x1b[201~after\r"
        self.assertEqual(tr.feed(data), b"\x1b[200~hello\rworld\x1b[201~after" + ENTER_SEQ)

    def test_escape_and_osc_sequences_pass_through(self):
        tr = Translator()
        data = b"\x1b[A\x1b]11;rgb:0000/0000/0000\x07\x1b[31mok"
        self.assertEqual(tr.feed(data), data)

    def test_mouse_selection_copies_text(self):
        grid = ScreenGrid(rows=3, cols=20)
        grid.feed(b"\x1b[2J\x1b[Hhello")
        tr = Translator(grid)
        mouse = b"\x1b[<0;1;1M\x1b[<32;5;1M\x1b[<0;5;1m"
        self.assertEqual(tr.feed(mouse), mouse)
        self.assertEqual(tr.copy_events, ["hello"])

    def test_arrow_escape_does_not_trigger_mouse_selection(self):
        grid = ScreenGrid(rows=3, cols=20)
        grid.feed(b"hello")
        tr = Translator(grid)
        tr.feed(b"\x1b[<0;1;1M\x1b[<32;5;1M")
        self.assertIsNotNone(tr.sel)


class TestScreenGrid(unittest.TestCase):
    def test_text_range_multiline(self):
        grid = ScreenGrid(rows=5, cols=20)
        grid.feed(b"\x1b[2J\x1b[Hhello\r\nworld")
        self.assertEqual(grid.text_range(1, 1, 1, 5), "hello")
        self.assertEqual(grid.text_range(1, 1, 2, 5), "hello\nworld")

    def test_resize_preserves_content(self):
        grid = ScreenGrid(rows=4, cols=10)
        grid.feed(b"abc")
        grid.resize(6, 12)
        self.assertEqual(grid.text_range(1, 1, 1, 3), "abc")
        self.assertEqual((grid.rows, grid.cols), (6, 12))


if __name__ == "__main__":
    unittest.main()
