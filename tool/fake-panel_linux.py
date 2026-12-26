#!/usr/bin/env python3
"""가상 KWin 시험용 — 화면 가장자리에 자리를 예약하는 가짜 패널 (#932).

    python3 tool/fake-panel_linux.py <준비 파일> <모니터 번호>:<top|bottom|left|right>:<두께> [...]

가상 KWin (`kwin_wayland --virtual`) 에는 패널이 없어서 KWin 의 배치 영역이 화면 전부다. 앱은 KDE
Plasma 에서 본 창을 놓을 영역을 둘에서 받는다 — plasmashell 의 답과 KWin 이 알려 주는 배치 영역의
크기 (`src/host/linux/plasma_placement.zig` 의 `fitToPlacementBounds`). 둘이 실제처럼 맞물리려면
KWin 쪽에도 패널이 있어야 한다. 그래서 layer-shell 로 두께만큼 자리를 예약한 (exclusive zone) 빈
창을 띄운다. plasmashell 쪽 답은 `fake-plasmashell_linux.py` 가 한다.

  - 진짜 패널이 떠 있는 모양 (floating) 은 "KWin 에는 두께만 예약하고 plasmashell 은 여백까지 뺀
    영역을 답한다" 이다. 이 도구의 두께를 plasmashell 답보다 작게 주면 그 모양이 된다.
  - 창이 다 뜨면 준비 파일에 `ready` 를 적는다.
"""
import os
import sys
from ctypes import CDLL

# GTK4 는 시작할 때 설정을 읽으려고 포털 (org.freedesktop.portal.Desktop) 을 부른다. 시험용 D-Bus 세션은
# 화면 주소 (WAYLAND_DISPLAY) 를 모르는 채로 서비스를 띄워서, 포털의 KDE 쪽 부품과 ksecretd 가 화면을
# 못 찾고 abort 한다 — 띄울 때마다 코어덤프 16 개. 이 패널은 포털이 필요 없으니 부르지 않는다.
os.environ.setdefault("GDK_DEBUG", "no-portals")

# gtk4-layer-shell 은 libwayland 보다 먼저 올라와야 한다 (그 라이브러리 README 의 Python 안내).
CDLL("libgtk4-layer-shell.so")

import gi  # noqa: E402

gi.require_version("Gtk", "4.0")
gi.require_version("Gtk4LayerShell", "1.0")
from gi.repository import Gdk, GLib, Gtk  # noqa: E402
from gi.repository import Gtk4LayerShell as Layer  # noqa: E402

EDGES = {
    "top": Layer.Edge.TOP,
    "bottom": Layer.Edge.BOTTOM,
    "left": Layer.Edge.LEFT,
    "right": Layer.Edge.RIGHT,
}
# 패널은 예약하는 변과 그 양옆 변에 붙는다 — 그 변을 따라 화면 끝까지 늘어난다.
SPAN = {
    "top": ("top", "left", "right"),
    "bottom": ("bottom", "left", "right"),
    "left": ("left", "top", "bottom"),
    "right": ("right", "top", "bottom"),
}


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    ready_path = sys.argv[1]
    specs = []
    for arg in sys.argv[2:]:
        index, edge, size = arg.split(":")
        specs.append((int(index), edge, int(size)))

    app = Gtk.Application(application_id="dev.tildaz.fakepanel")

    def activate(application: Gtk.Application) -> None:
        monitors = Gdk.Display.get_default().get_monitors()
        for index, edge, size in specs:
            window = Gtk.Window(application=application)
            Layer.init_for_window(window)
            Layer.set_namespace(window, "tildaz-fake-panel")
            Layer.set_layer(window, Layer.Layer.TOP)
            if index < monitors.get_n_items():
                Layer.set_monitor(window, monitors.get_item(index))
            for name in SPAN[edge]:
                Layer.set_anchor(window, EDGES[name], True)
            Layer.set_exclusive_zone(window, size)
            if edge in ("top", "bottom"):
                window.set_default_size(1, size)
            else:
                window.set_default_size(size, 1)
            window.present()

        def ready() -> bool:
            with open(ready_path, "w", encoding="utf-8") as handle:
                handle.write("ready\n")
            return False

        GLib.timeout_add(400, ready)

    app.connect("activate", activate)
    return app.run([])


if __name__ == "__main__":
    sys.exit(main())
