<!--
Copyright © 2026 Gornskew Enterprises

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as
published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version.  Distributed WITHOUT
ANY WARRANTY; see <https://www.gnu.org/licenses/agpl-3.0.html>.
-->

# Customizing Readymax

## Your own settings

Put them in `~/.emacs-local`, an Emacs Lisp file that is read last each
time Emacs starts. A second file, `~/.emacs-local-early`, is read before
the packages are set up. Neither belongs in this repository, and an update
never touches them.

## Icons

The dashboard and the agenda use icons in one of four styles:

| Style | What it shows | When to use it |
|-------|---------------|----------------|
| `colorful` | emoji | the default |
| `unicode` | plain geometric symbols | when emoji are missing or push columns out of line |
| `nerd` | flat, single-color icons | when your terminal uses a Nerd Font |
| `ascii` | ASCII characters | on a serial console or a very old terminal |

`M-x skewed-icons-set-style` switches at once. To keep a style, put it in
`~/.emacs-local`:

```elisp
(setq skewed-icons-style 'nerd)
```

For the `nerd` style, download a font from
[nerdfonts.com](https://www.nerdfonts.com/font-downloads) (Hack, FiraCode,
JetBrainsMono and Meslo are common choices), install it on the machine
your terminal runs on, and select it in the terminal's own settings. If
the icons appear as question marks or empty boxes, the terminal is not
using that font.

## A gentler frame for someone new to Emacs

One person can have a friendlier frame while everybody else's stays as it
is. Start a client with one variable set:

```bash
SKEWED_EMACS_NEWCOMER=1 emacsclient -t FILE
```

That frame gets:

- the menu bar, and one line across the top saying how to save and how to
  leave;
- `Ctrl-S` to save and `Ctrl-Z` to undo;
- `Ctrl-C`, `Ctrl-X` and `Ctrl-V` to copy, cut and paste. Copy and cut
  apply while text is selected; otherwise, and when another key follows at
  once, they stay the prefix keys Emacs uses;
- a list of the possible next keys after a pause on a prefix key;
- the mouse in a terminal: click, drag, wheel and menus.

Other ways to turn it on and off:

- **For every frame:** set the variable in the environment Emacs starts
  in, or put `(setq skewed-newcomer-default t)` in `~/.emacs-local`. A
  client can still opt out with `SKEWED_EMACS_NEWCOMER=0`.
- **From inside Emacs:** `M-x skewed-newcomer-toggle` switches the selected
  frame.
- **Behind the web terminal:** with `ttyd -a` among `WEBTERM_ARGS`, a
  second `?arg=` in the URL can tell the `WEBTERM_ENTRY` script to export
  the variable before it runs `emacsclient -t`.

Copying to your own machine's clipboard is up to the terminal. In a
browser terminal with the mouse on, Shift-drag selects text for the
browser to copy, and Ctrl-Shift-V pastes.

The comments in `dot-files/emacs.d/etc/skewed-newcomer.el` say which parts
belong to one frame and which are shared while such a frame exists.
