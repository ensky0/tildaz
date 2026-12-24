#!/usr/bin/env python3
"""가상 KWin (`kwin_wayland --virtual`) 안에 마우스 · 키를 넣는다 (`org_kde_kwin_fake_input`, #929).

    WAYLAND_DISPLAY=wl-raise python3 tool/kwin-input_linux.py click 300 400   # 왼쪽 클릭 (논리 좌표)
    … key f1 · key ctrl+shift+i · type 'echo hi' · sleep 200                  # 여러 명령은 `,` 로 잇는다

KWin 은 `zwp_virtual_keyboard_v1` · `zwlr_virtual_pointer_v1` 을 내주지 않아 `vkbd_linux.py` · `vptr_linux.py`
를 못 쓴다. 이 프로토콜은 허락받은 앱만 쓸 수 있어서, 시험용 KWin 을 `KWIN_WAYLAND_NO_PERMISSION_CHECKS=1`
로 띄워야 한다. 사용자의 KWin 에서는 붙지 못하고 끝난다. 키는 US 배열이다.
"""
import struct
import sys
import time

sys.dont_write_bytecode = True  # 저장소에 __pycache__ 를 남기지 않는다
from vptr_linux import Wayland, wl_string

ROWS = {2: "1234567890-=", 16: "qwertyuiop[]", 30: "asdfghjkl;'`", 43: "\\zxcvbnm,./"}
KEYS = {c: base + i for base, row in ROWS.items() for i, c in enumerate(row)}
KEYS.update({" ": 57, "esc": 1, "return": 28, "space": 57, "f11": 87, "f12": 88})
KEYS.update({f"f{n}": 58 + n for n in range(1, 11)})
MODS = {"ctrl": 29, "shift": 42, "alt": 56, "super": 125}


def main():
    wl = Wayland()
    dev, _ = wl.bind("org_kde_kwin_fake_input", 4)
    wl.send(dev, 0, wl_string("tildaz-check") + wl_string("test"))

    def key(code, down):
        wl.send(dev, 10, struct.pack("<II", code, down))
        wl.roundtrip()

    def chord(names):
        codes = [MODS.get(n) or KEYS[n] for n in names]
        for c in codes:
            key(c, 1)
        for c in reversed(codes):
            key(c, 0)

    for command in " ".join(sys.argv[1:]).split(" , "):
        verb, _, rest = command.partition(" ")
        if verb == "click":
            x, y = (int(float(v) * 256) for v in rest.split())
            wl.send(dev, 9, struct.pack("<ii", x, y))
            wl.roundtrip()
            for down in (1, 0):
                wl.send(dev, 2, struct.pack("<II", 0x110, down))
                wl.roundtrip()
        elif verb == "key":
            chord(rest.lower().split("+"))
        elif verb == "type":
            for c in rest:
                chord([c])
        elif verb == "sleep":
            time.sleep(int(rest) / 1000)
        else:
            raise SystemExit(f"모르는 명령: {command}")


main()
