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

- `hidden_start` is renamed to `auto_start_hidden`, and it now defaults to `true`. It only hides the window when TildaZ starts at login; starting TildaZ yourself always shows it. Your old `hidden_start` line is ignored, and the startup notice lists both names until you delete `hidden_start` (and add `auto_start_hidden = false` if you want the window at login). ([#900](https://github.com/ensky0/tildaz/issues/900))
- Closing the last tab quits TildaZ again. v0.10.11 briefly changed this to hide the window instead. Configs created by v0.10.11 have `on_last_tab_close = "hide"` written in them, so change it to `"quit"` if you want `exit` to quit. ([#900](https://github.com/ensky0/tildaz/issues/900))

## Body candidates

- TildaZ starts hidden at login and waits for the hotkey. Starting it yourself still shows the window. ([#900](https://github.com/ensky0/tildaz/issues/900))
- Closing the last tab quits TildaZ again, as it did before v0.10.11. ([#900](https://github.com/ensky0/tildaz/issues/900))
- New **Quit TildaZ** item at the bottom of the `⋯` menu. ([#900](https://github.com/ensky0/tildaz/issues/900))
