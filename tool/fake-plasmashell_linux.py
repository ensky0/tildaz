#!/usr/bin/env python3
"""가상 KWin 시험용 — plasmashell 의 `StrutManager.availableScreenRect` 를 흉내 낸다 (#932).

    python3 tool/fake-plasmashell_linux.py <기록 파일> <x,y,w,h> [<화면 이름>=<x,y,w,h> ...]

가상 KWin (`kwin_wayland --virtual`) 에는 plasmashell 이 없다. 앱은 KDE Plasma 에서 본 창을 놓을 영역
("패널을 뺀 화면") 을 그 서비스에 묻는다 (`src/host/linux/plasma_placement.zig`). 그래서 시험용 D-Bus
세션에 같은 이름 · 경로 · 메서드로 답하는 서비스를 띄운다. 사용자의 세션 버스에서는 띄우지 않는다 —
진짜 plasmashell 의 이름과 겹친다.

  - 화면 이름마다 답을 따로 줄 수 있다 (`Virtual-1=1600,40,1600,860`). 없는 이름은 첫 값으로 답한다 —
    진짜 plasmashell 도 모르는 이름에 기본 화면의 값을 답한다.
  - 받은 요청을 기록 파일에 적는다 (`availableScreenRect <이름> -> x,y,w,h`). 준비되면 `ready` 를 적는다.
  - `<기록 파일>.rect` 가 있으면 그 내용 (x,y,w,h) 으로 모든 답을 바꾼다 — 패널이 바뀐 척할 때 쓴다.
"""
import os
import sys

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib  # noqa: E402

INTROSPECTION = """
<node>
  <interface name='org.kde.PlasmaShell.StrutManager'>
    <method name='availableScreenRect'>
      <arg type='s' name='screenName' direction='in'/>
      <arg type='(iiii)' direction='out'/>
    </method>
  </interface>
</node>
"""


def parse_rect(text):
    values = tuple(int(v) for v in text.split(","))
    if len(values) != 4:
        raise ValueError(text)
    return values


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    log_path = sys.argv[1]
    default = parse_rect(sys.argv[2])
    per_screen = {}
    for arg in sys.argv[3:]:
        name, _, text = arg.partition("=")
        per_screen[name] = parse_rect(text)

    def note(line):
        with open(log_path, "a") as f:
            f.write(line + "\n")

    def on_call(_conn, _sender, _path, _iface, _method, params, invocation):
        screen = params.unpack()[0]
        rect = per_screen.get(screen, default)
        override = log_path + ".rect"
        if os.path.exists(override):
            with open(override) as f:
                rect = parse_rect(f.read().strip())
        note("availableScreenRect %s -> %s" % (screen, ",".join(map(str, rect))))
        invocation.return_value(GLib.Variant("((iiii))", (rect,)))

    def on_bus(conn, _name):
        interface = Gio.DBusNodeInfo.new_for_xml(INTROSPECTION).interfaces[0]
        conn.register_object("/StrutManager", interface, on_call, None, None)

    loop = GLib.MainLoop()
    failed = []

    def on_lost(_conn, _name):
        # 콜백 안의 예외는 loop 를 끝내지 못한다. 표시만 하고 loop 를 멈춘다.
        failed.append(True)
        loop.quit()

    Gio.bus_own_name(
        Gio.BusType.SESSION,
        "org.kde.plasmashell",
        Gio.BusNameOwnerFlags.DO_NOT_QUEUE,
        on_bus,
        lambda _conn, _name: note("ready"),
        on_lost,
    )
    loop.run()
    if failed:
        sys.exit("org.kde.plasmashell 이름을 못 얻었다 — 진짜 plasmashell 이 있는 세션 버스다")


if __name__ == "__main__":
    main()
