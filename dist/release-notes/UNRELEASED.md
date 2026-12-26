# Unreleased

**This file is not a release note. It is a carrier.**

What goes into a release note is known when the change is made, but it is only
published much later. Nothing used to carry it across that gap, so it lived in
someone's memory. Add the line here in the PR that causes it; the release checklist
(`AGENTS.md`, step 2) folds this file into `vX.Y.Z.md` and empties it.

Two sections, because they land in different places and have different bars.

- **Upgrade notes** — something a person must know or *do* when upgrading. Goes to the
  `Upgrade notes` section, which is exempt from the 5-line body limit.
- **Body candidates** — user-visible improvements worth the note's body. The body is
  capped at 5 lines, so this is a shortlist to choose from, not a list to paste.
  Cut anything only a maintainer would notice.

Internal changes belong in neither.

## Upgrade notes

- Linux: updating from 0.11.2 or older still needs TildaZ to quit first. The installer says so and changes nothing. Later updates work while TildaZ runs. ([#926](https://github.com/ensky0/tildaz/issues/926))
- Linux: TildaZ now goes behind a window you click (KDE Plasma, GNOME, Cinnamon, COSMIC). To keep it on top as before, set `always_on_top = true`. ([#929](https://github.com/ensky0/tildaz/issues/929))
- KDE Plasma: TildaZ now shows only on the virtual desktop where you opened it. Press the hotkey on another desktop to open it there. `always_on_top = true` keeps the old behavior. ([#932](https://github.com/ensky0/tildaz/issues/932))
- GNOME: log out and back in once after updating. Until then the old extension keeps TildaZ on top. ([#929](https://github.com/ensky0/tildaz/issues/929))

## Body candidates

- When TildaZ is behind another window, the hotkey now brings it to the front instead of hiding it. On KDE Plasma, GNOME, Cinnamon and COSMIC, TildaZ now goes behind a window you click, as on macOS and Windows. `always_on_top = true` keeps it on top. ([#929](https://github.com/ensky0/tildaz/issues/929))
- KDE Plasma: a window you click comes in front of TildaZ, and other windows keep their order. Before, TildaZ went behind every window. ([#932](https://github.com/ensky0/tildaz/issues/932))
- Windows: a window you click now always comes in front of TildaZ. Before, TildaZ often stayed over it. ([#929](https://github.com/ensky0/tildaz/issues/929))
- Update TildaZ in the `⋯` menu (or `tildaz --update`) installs the latest release while TildaZ is running. Quit and start TildaZ again to use the new version. ([#926](https://github.com/ensky0/tildaz/issues/926))
