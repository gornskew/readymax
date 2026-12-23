<!--
Copyright © 2026 Gornskew Enterprises

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as
published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version.  Distributed WITHOUT
ANY WARRANTY; see <https://www.gnu.org/licenses/agpl-3.0.html>.
-->

# Suiting Up: Readymax in Your Own Emacs

This is the space suit: the Readymax scrolls (its configuration files)
worn by an Emacs already living on the dock (your own machine), with no
room (container) around it. If you run Readymax with `docker/run` or
aboard a Basilisk ship, you do not need any of this.

You need Git and Emacs 29 or later. Node.js 22 or later is needed only to
connect AI agents.

## Installing

```bash
git clone https://github.com/gornskew/readymax
cd readymax
./setup --dry-run   # shows what it would do, and changes nothing
./setup
```

`./setup` makes a symbolic link in your home directory for each file in
`dot-files/`: `~/.emacs.d`, `~/.bash_profile`, `~/.bashrc`, `~/.zshrc`,
`~/.tmux.conf` and a few others. What it does when a name is already
taken:

| What is there | What happens |
|---------------|--------------|
| a real file or directory | it is left alone, with a message; `--force` moves it to a name ending in `-pre-skewed-emacs-` and the date, and makes the link |
| a link to somewhere else, or a broken one | it is renamed with `-pre-skewed-emacs` at the end, replacing an earlier backup of that name |
| the right link | nothing |

So if you already have an `~/.emacs.d` directory, plain `./setup` does not
replace it. Back up your own files before using `--force`. Emacs also
prefers a `~/.emacs` file over `~/.emacs.d/init.el`, so move one out of
the way if you have it.

If you already have an Emacs setup you like, try this one beside it first:

```bash
./setup --shadow-suffix=trial
emacs -q --load ~/.emacs.d-trial/init.el
```

## Options

| Option | What it does |
|--------|--------------|
| `--dry-run` | shows what would happen, and changes nothing |
| `--force` | replaces files, directories and links that are in the way, after renaming them |
| `--shadow-suffix=NAME` | adds `-NAME` to every link, for example `~/.emacs.d-NAME` |
| `--scrub-shadow-suffix=NAME` | removes the links that end in `-NAME` |
| `--scrub-shadow-suffix=` | removes the plain links that point into this clone |
| `--with-mcp` | lets AI agents evaluate code in this Emacs, after you confirm; read [HOST_EMACS_MCP.md](HOST_EMACS_MCP.md) first |

Removing one set of links and making another can be done together:

```bash
./setup --scrub-shadow-suffix=trial --shadow-suffix=work
```

## Where things are

- `dot-files/emacs.d/init.el` is read first when Emacs starts.
- `dot-files/emacs.d/etc/` holds the rest of the configuration, one file
  for each subject.
- `dot-files/emacs.d/sideloaded/` holds packages carried in this
  repository: SLIME, Glime and the Lisply backend.
- Your own settings go in `~/.emacs-local`; see
  [CUSTOMIZING.md](CUSTOMIZING.md).
