#!/usr/bin/env python3
"""opengoose pty bridge: run a command on a fresh pty, forwarding the
host terminal's stdin/stdout, with two translations for the pinned
OpenCode GHCR beta's TUI quirks:

1. Enter: bare CR -> Kitty CSI-u Enter (ESC [ 13 ; 1 u). The beta's
   parser only accepts Enter in that form when TERM contains "kitty",
   but it never negotiates Kitty mode with the terminal, so real
   terminals send CR and Enter appears dead (verified). Everything
   else (escape sequences, bracketed paste content) passes through
   byte-identical.

2. Copy: the beta never emits OSC52 for mouse selection (verified
   extensively: no OSC52 under mouse drags, keyboard selection, or
   Ctrl+Shift+C, with or without full Kitty negotiation). So this
   bridge reconstructs the screen from the app's output, tracks SGR
   mouse drags in the input stream, and on mouse release copies the
   selected text itself: via wl-copy/xclip/xsel when available on the
   host, else by emitting OSC52 to the host terminal. Selections made
   with the terminal's own native mechanism (e.g. kitty Shift+drag)
   bypass the app and the bridge alike and keep working as before.

Usage: opengoose-pty.py [--] <command> [args...]
"""
import base64
import codecs
import fcntl
import os
import select
import shutil
import signal
import struct
import subprocess
import sys
import termios
import tty
import unicodedata

ENTER_SEQ = b"\x1b[13;1u"
PASTE_END = b"\x1b[201~"


class ScreenGrid:
    """Minimal streaming VT screen reconstruction (cursor moves,
    erase operations, wrapping, scrolling). Enough to extract mouse
    selections from what the app actually drew. Parse errors are
    swallowed by the caller."""

    def __init__(self, rows=40, cols=120):
        self.rows, self.cols = max(1, rows), max(1, cols)
        self.grid = [[" "] * self.cols for _ in range(self.rows)]
        self.r = self.c = 0
        self._dec = codecs.getincrementaldecoder("utf-8")("replace")
        self._state = "ground"
        self._params = ""

    def resize(self, rows, cols):
        if rows == self.rows and cols == self.cols:
            return
        new = [[" "] * cols for _ in range(rows)]
        for i in range(min(rows, self.rows)):
            for j in range(min(cols, self.cols)):
                new[i][j] = self.grid[i][j]
        self.grid, self.rows, self.cols = new, max(1, rows), max(1, cols)
        self.r = min(self.r, self.rows - 1)
        self.c = min(self.c, self.cols - 1)

    def _linefeed(self):
        if self.r >= self.rows - 1:
            self.grid.pop(0)
            self.grid.append([" "] * self.cols)
        else:
            self.r += 1

    def _put(self, ch):
        w = 2 if unicodedata.east_asian_width(ch) in "WF" else (
            0 if unicodedata.combining(ch) else 1)
        if w == 0:
            return
        if 0 <= self.r < self.rows and 0 <= self.c < self.cols:
            self.grid[self.r][self.c] = ch
            if w == 2 and self.c + 1 < self.cols:
                self.grid[self.r][self.c + 1] = ""
        self.c += w
        if self.c >= self.cols:
            self.c = 0
            self._linefeed()

    def _csi(self, params, final):
        priv = params.startswith("?")
        nums = []
        for p in params.lstrip("?<>").split(";"):
            try:
                nums.append(int(p) if p else 0)
            except ValueError:
                nums.append(0)

        def a(i, d):
            return nums[i] if i < len(nums) and nums[i] else d

        if priv:
            return
        if final in "Hf":
            self.r = max(0, a(0, 1) - 1)
            self.c = max(0, a(1, 1) - 1)
        elif final == "A":
            self.r = max(0, self.r - a(0, 1))
        elif final == "B":
            self.r = min(self.rows - 1, self.r + a(0, 1))
        elif final == "C":
            self.c = min(self.cols - 1, self.c + a(0, 1))
        elif final == "D":
            self.c = max(0, self.c - a(0, 1))
        elif final == "E":
            self.r = min(self.rows - 1, self.r + a(0, 1)); self.c = 0
        elif final == "F":
            self.r = max(0, self.r - a(0, 1)); self.c = 0
        elif final == "G":
            self.c = max(0, a(0, 1) - 1)
        elif final == "d":
            self.r = max(0, a(0, 1) - 1)
        elif final == "J":
            m = a(0, 0)
            if m == 2:
                self.grid = [[" "] * self.cols for _ in range(self.rows)]
            elif m == 0:
                for cc in range(self.c, self.cols):
                    self.grid[self.r][cc] = " "
                for rr in range(self.r + 1, self.rows):
                    self.grid[rr] = [" "] * self.cols
        elif final == "K":
            m = a(0, 0)
            if m == 0:
                for cc in range(self.c, self.cols):
                    self.grid[self.r][cc] = " "
            elif m == 2:
                self.grid[self.r] = [" "] * self.cols

    def feed(self, data: bytes):
        for ch in self._dec.decode(data):
            st = self._state
            if st == "ground":
                if ch == "\x1b":
                    self._state = "esc"
                elif ch == "\r":
                    self.c = 0
                elif ch == "\n":
                    self._linefeed()
                elif ch == "\x08":
                    self.c = max(0, self.c - 1)
                elif ord(ch) >= 32:
                    self._put(ch)
            elif st == "esc":
                if ch == "[":
                    self._state = "csi"; self._params = ""
                elif ch == "]":
                    self._state = "osc"
                elif ch in "P_X^":
                    self._state = "str"  # DCS/APC/PM/SOS: skip to ST/BEL
                else:
                    self._state = "ground"  # two-char escapes, charset designations approximated
                    if ch in "()#%":
                        self._state = "charset"
            elif st == "charset":
                self._state = "ground"
            elif st == "csi":
                if "@" <= ch <= "~":
                    self._csi(self._params, ch)
                    self._state = "ground"
                else:
                    self._params += ch
            elif st in ("osc", "str"):
                if ch == "\x07":
                    self._state = "ground"
                elif ch == "\x1b":
                    self._state = "str_esc"
            elif st == "str_esc":
                self._state = "ground"

    def text_range(self, r1, c1, r2, c2):
        """1-based inclusive range; caller normalizes order."""
        lines = []
        for r in range(r1 - 1, r2):
            lo = c1 - 1 if r == r1 - 1 else 0
            hi = c2 if r == r2 - 1 else self.cols
            lines.append("".join(self.grid[r][lo:hi]).rstrip())
        while lines and not lines[0].strip():
            lines.pop(0)
        while lines and not lines[-1].strip():
            lines.pop()
        return "\n".join(lines)


class Translator:
    """Stateful input translator: NORMAL -> ESC/CSI/OSC/PASTE, plus
    SGR-mouse selection tracking for clipboard synthesis."""

    def __init__(self, grid=None):
        self.mode = "normal"
        self.seq = bytearray()   # current escape sequence bytes (after ESC)
        self.paste_tail = b""    # trailing window for paste-end detection
        self.grid = grid
        self.sel = None          # (r1, c1, r2, c2) 1-based, in progress
        self.copy_events = []    # selected texts completed since last drain

    def _mouse(self, seq: bytes, final: bytes):
        # seq like b"[<0;10;5M" / b"[<0;10;5m"
        try:
            parts = seq[2:-1].split(b";")
            btn, x, y = int(parts[0]), int(parts[1]), int(parts[2])
        except Exception:
            return
        if final == b"M" and (btn & 32) == 0 and (btn & 3) == 0:
            self.sel = (y, x, y, x)  # press (left button)
        elif final == b"M" and (btn & 32) and self.sel is not None:
            self.sel = (self.sel[0], self.sel[1], y, x)  # drag motion
        elif final == b"m" and self.sel is not None:
            r1, c1, _, _ = self.sel
            r2, c2 = y, x
            self.sel = None
            if self.grid is None:
                return
            if (r2, c2) < (r1, c1):
                r1, c1, r2, c2 = r2, c2, r1, c1
            r1 = max(1, min(r1, self.grid.rows)); r2 = max(1, min(r2, self.grid.rows))
            c1 = max(1, min(c1, self.grid.cols)); c2 = max(1, min(c2, self.grid.cols))
            try:
                text = self.grid.text_range(r1, c1, r2, c2)
            except Exception:
                return
            if text.strip():
                self.copy_events.append(text)

    def feed(self, data: bytes) -> bytes:
        out = bytearray()
        for b in data:
            byte = bytes((b,))
            if self.mode == "paste":
                out += byte
                self.paste_tail = (self.paste_tail + byte)[-len(PASTE_END):]
                if self.paste_tail == PASTE_END:
                    self.mode = "normal"
                    self.paste_tail = b""
                continue
            if self.mode == "normal":
                if b == 0x1B:  # ESC
                    out += byte
                    self.mode = "esc"
                    self.seq = bytearray()
                elif b == 0x0D:  # CR -> Kitty Enter (press)
                    out += ENTER_SEQ
                else:
                    out += byte
                continue
            if self.mode == "esc":
                out += byte
                self.seq += byte
                if byte == b"[":
                    self.mode = "csi"
                elif byte == b"]":
                    self.mode = "osc"
                else:
                    self.mode = "normal"
                continue
            if self.mode == "csi":
                out += byte
                self.seq += byte
                if 0x40 <= b <= 0x7E:  # final byte
                    seq = bytes(self.seq)
                    if seq == b"[200~":
                        self.mode = "paste"
                        self.paste_tail = b""
                    else:
                        self.mode = "normal"
                        if seq.startswith(b"[<"):
                            self._mouse(seq, byte)
                    self.seq = bytearray()
                continue
            if self.mode == "osc":
                out += byte
                if b == 0x07:  # BEL terminates OSC
                    self.mode = "normal"
                elif b == 0x1B:
                    self.mode = "osc_esc"
                continue
            if self.mode == "osc_esc":
                out += byte
                self.mode = "normal"  # ST (ESC \) or aborted OSC
                continue
        return bytes(out)


def set_clipboard(text: str) -> bool:
    """Try host clipboard tools; return True on success."""
    data = text.encode()
    candidates = []
    if os.environ.get("WAYLAND_DISPLAY"):
        candidates.append(["wl-copy"])
    candidates += [["xclip", "-selection", "clipboard"],
                   ["xsel", "--clipboard", "--input"]]
    for cmd in candidates:
        if not shutil.which(cmd[0]):
            continue
        try:
            subprocess.run(cmd, input=data, timeout=3, check=True,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return True
        except Exception:
            continue
    return False


def emit_copy(text: str):
    """Deliver copied text to the host clipboard (tool if available,
    else OSC52 to the host terminal)."""
    if not set_clipboard(text):
        b64 = base64.b64encode(text.encode()).decode()
        os.write(1, f"\x1b]52;c;{b64}\x07".encode())


def copy_winsize(dst_fd):
    try:
        sz = os.get_terminal_size(1)
        fcntl.ioctl(dst_fd, termios.TIOCSWINSZ,
                    struct.pack("HHHH", sz.lines, sz.columns, 0, 0))
    except Exception:
        pass


def main():
    cmd = sys.argv[1:]
    if cmd and cmd[0] == "--":
        cmd = cmd[1:]
    if not cmd:
        return 2
    debug = bool(os.environ.get("OPENGOOSE_PTY_DEBUG"))
    if debug:
        print(f"opengoose-pty: child={cmd} pid->", file=sys.stderr, flush=True)
    master, slave = os.openpty()
    copy_winsize(slave)
    try:
        _sz = os.get_terminal_size(1)
        _rows, _cols = _sz.lines, _sz.columns
    except Exception:
        _rows, _cols = 40, 120
    grid = ScreenGrid(_rows, _cols)
    proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave,
                            close_fds=True)
    os.close(slave)

    old_attr = None
    if sys.stdin.isatty():
        try:
            old_attr = termios.tcgetattr(0)
            tty.setraw(0)
        except Exception:
            old_attr = None

    def on_winch(_signo, _frame):
        copy_winsize(master)
        try:
            sz = os.get_terminal_size(1)
            grid.resize(sz.lines, sz.columns)
        except Exception:
            pass

    try:
        signal.signal(signal.SIGWINCH, on_winch)
    except Exception:
        pass

    tr = Translator(grid)
    stdin_open = True
    try:
        while True:
            if proc.poll() is not None:
                # drain any remaining output, then exit
                while True:
                    r, _, _ = select.select([master], [], [], 0.2)
                    if master not in r:
                        break
                    try:
                        chunk = os.read(master, 65536)
                    except OSError:
                        chunk = b""
                    if not chunk:
                        break
                    try:
                        grid.feed(chunk)
                    except Exception:
                        pass
                    os.write(1, chunk)
                break
            fds = [master] + ([0] if stdin_open else [])
            r, _, _ = select.select(fds, [], [], 0.25)
            if 0 in r and stdin_open:
                try:
                    data = os.read(0, 65536)
                except OSError:
                    data = b""
                if data:
                    translated = tr.feed(data)
                    if debug:
                        print(f"opengoose-pty: in={data!r} out={translated!r}",
                              file=sys.stderr, flush=True)
                    try:
                        os.write(master, translated)
                    except OSError:
                        pass
                    while tr.copy_events:
                        text = tr.copy_events.pop(0)
                        if debug:
                            print(f"opengoose-pty: copy={text!r}",
                                  file=sys.stderr, flush=True)
                        try:
                            emit_copy(text)
                        except Exception:
                            pass
                else:
                    stdin_open = False
            if master in r:
                try:
                    chunk = os.read(master, 65536)
                except OSError:
                    chunk = b""
                if chunk:
                    try:
                        grid.feed(chunk)
                    except Exception:
                        pass
                    os.write(1, chunk)
    finally:
        if old_attr is not None:
            try:
                termios.tcsetattr(0, termios.TCSADRAIN, old_attr)
            except Exception:
                pass
        try:
            os.close(master)
        except OSError:
            pass

    rc = proc.wait()
    return 128 + (-rc) if rc < 0 else rc


if __name__ == "__main__":
    sys.exit(main())
