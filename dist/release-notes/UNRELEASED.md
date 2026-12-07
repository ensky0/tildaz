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

- Closing the last tab no longer quits TildaZ. It opens a new shell and hides the window, so the hotkey keeps working. To get the old behavior, set `on_last_tab_close = "quit"` in your config. Existing configs do not have this key, so the startup notice mentions it once. ([#877](https://github.com/ensky0/tildaz/issues/877))

## Body candidates

- TildaZ now stays ready behind its hotkey when the last shell exits, instead of quitting (`on_last_tab_close`). ([#877](https://github.com/ensky0/tildaz/issues/877))
- New **Key Identifier Tool** (in the `⋯` menu, or `tildaz --key`): press any key to see the name to write in the config file. ([#869](https://github.com/ensky0/tildaz/issues/869))
- The global hotkey works again on Cinnamon 6.8. ([#880](https://github.com/ensky0/tildaz/issues/880))
- On Cinnamon, the window now takes keyboard focus as soon as it opens. ([#883](https://github.com/ensky0/tildaz/issues/883))
- Dialogs look the same on Linux and Windows: a frameless rounded box with pill buttons. On Windows, Tab now moves between the text and the buttons. ([#872](https://github.com/ensky0/tildaz/issues/872), [#884](https://github.com/ensky0/tildaz/issues/884))
