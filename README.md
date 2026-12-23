<!--
Copyright © 2026 Gornskew Enterprises

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as
published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version.  Distributed WITHOUT
ANY WARRANTY; see <https://www.gnu.org/licenses/agpl-3.0.html>.
-->

> [!IMPORTANT]
> **Looking for Skewed Emacs?**  The plain-language "corporate" fork
> lives at [genworks/readymacs](https://github.com/genworks/readymacs).
>
> This repository (`readymax`) is the gaming-language upstream and is
> maintained separately.  A clone whose `origin` still points at
> `gornskew/skewed-emacs` lands here; to follow the fork instead:
>
> ```bash
> git remote set-url origin https://github.com/genworks/readymacs.git
> ```

# Readymax: a Ship's Ready Room

Readymax is a complete GNU Emacs setup, ready-made in a container image,
that you and an AI agent can use at the same time. The agent works in the
same running Emacs as you: the same files and buffers, the same REPLs,
the same org-mode agenda. The packages are installed and compiled, and
the settings, a dashboard and an agenda are in place. The same setup can
also go into an Emacs already on your machine.

![The Readymax dashboard](img/readymax-dashboard.png)

<!-- demo GIF: record per docs/DEMO_GIF.md, save as img/demo.gif, then
     uncomment:
![30-second demo](img/demo.gif)
-->

## Try it

You need Git and Docker (on a Mac, Docker Desktop).

```bash
git clone https://github.com/gornskew/readymax
cd readymax
docker/run -d
docker exec -it readymax emacsclient -t
```

This starts a container named `readymax` and opens its Emacs in your
terminal. If you have a `~/projects/` directory it is mounted, writable,
at `/projects`. `C-c a d` opens Daily Focus, an org-mode agenda, and
offers starter files the first time. `docker stop readymax` ends it.

To connect an agent that speaks
[MCP](https://modelcontextprotocol.org), you also need Node.js, for
[Lisply-MCP](https://github.com/genworks/lisply-mcp), which stands between
the agent and Emacs:

```bash
git clone https://github.com/genworks/lisply-mcp
(cd lisply-mcp/scripts && npm ci --omit=dev)
claude mcp add readymax -- node "$PWD/lisply-mcp/scripts/mcp-wrapper.js" \
  --server-name readymax --backend-host 127.0.0.1 --http-host-port 7081
```

The last command is Claude Code's. Any other MCP client takes the same
`node ...` command in its own configuration.

## What the agent gets

| Tool | What it does |
|------|--------------|
| `lisp_eval` | evaluates Emacs Lisp in the running Emacs |
| `lisply_search` | searches an index of Readymax's own files and the Gendl source |
| `get_docs`, `get_docs_list` | the guides an agent should read first |
| `http_request` | reaches the HTTP services beside this Emacs |
| `ping_lisp` | checks that Emacs is answering |

On connecting, the agent is also told about a set of Emacs Lisp helpers
for reading, searching and editing files. They work through the buffers
you have open, refuse an edit that would unbalance a Lisp file, and put
a time limit on child processes, because one that hangs stops Emacs for
everybody.

**`lisp_eval` runs any code it is sent.** In the container, that code can
reach whatever you mounted, `~/projects/` included, and no password is
asked. So `docker/run` opens the port, 7081, to your own machine only.
`--http-host-address 0.0.0.0` opens it to other machines: do that only on
a network where everybody may run code in the container.

## Lisply: the protocol underneath

Emacs does not speak MCP here. It answers **Lisply**, a small protocol of
HTTP and JSON for evaluating code in a running Lisp and asking what else
it offers. [Gendl](https://gitlab.common-lisp.net/gendl/gendl) answers
the same protocol, and any other Lisp could.

Agents speak MCP, so a middleware normally stands between the two.
Lisply-MCP is the default one. It is written in JavaScript, but nothing
depends on that: you are free to replace it with another in the language
of your choice. [The protocol
description](https://github.com/genworks/lisply-mcp/blob/devo/BACKEND-REQS.md)
covers both sides, a Lisp that answers and a middleware that asks.

The Emacs side is a package of its own, separate from the rest of
Readymax, and works in any Emacs: see [its
README](dot-files/emacs.d/sideloaded/lisply-backend/README.md).

## What is in it

- SLIME, Paredit, Flycheck, Company, Magit, Org and the Doom themes,
  installed and natively compiled.
- A dashboard with your projects, today's agenda and the state of any
  Lisp services nearby.
- `webshot`, `webshot-clip` and `weblook`, which let an agent look at a
  web page at a real desktop or phone width.
- Claude Code, Gemini CLI, Codex and Grok Build, in the image variants
  that carry them ([docker/README.md](docker/README.md)).

The image comes in several sizes, listed in
[docker/BUILD.md](docker/BUILD.md).

## The Ready Room

Aboard a [Basilisk](https://gornskew.com/basilisk/index.html)-class
vessel, the ready room is the quiet room off the bridge where the ship's
business gets thought through. It comes with a Captain, of the
notoriously long-lived Gnu Emacs species, and a **Protocol Officer**, who
interviews arriving cyborgs, schools them in the ship's ways, and conducts
each to the crew member it came to see. The room keeps no cyborg of its
own. It receives them.

The Captain takes three postings, and all three can coexist on one
machine.

**Aboard ship.** A whole vessel comes up around the ready room, Gendl
rooms and all, from the
[Basilisk](https://github.com/gornskew/basilisk) shipyard:

```bash
git clone https://github.com/gornskew/basilisk
cd basilisk
./basilisk up
```

The dock (your machine) stays clean, but for two hails added to your
shell: `rmax` reaches the Captain in your terminal, `grmax` in a window of
his own.

**In the lifepod.** The room alone, set down at any dock with a vat
(Docker) fitted, no ship and no crew. This is `docker/run`, above.

**In the space suit.** No room at all: `./setup` links these scrolls into
your own account, for an Emacs already living on the dock. The suit's
hatch (the port cyborgs hail) stays sealed until you open it, because an
open hatch there hands your whole machine to whoever hails it. Read
[docs/SETUP.md](docs/SETUP.md) before suiting up, and
[docs/HOST_EMACS_MCP.md](docs/HOST_EMACS_MCP.md) before opening the hatch.

### The Chart Locker

Every casting carries a `lisply_search` index of Readymax's own scrolls
and the [Gendl](https://gitlab.common-lisp.net/gendl/gendl) engine's
source, so a room works standalone. Aboard ship the locker also takes on
the charts each resident brings, and a chart from the Gendl actually
flying outranks the one packed here. How it searches is in the backend's
[CLAUDE.md](dot-files/emacs.d/sideloaded/lisply-backend/CLAUDE.md); how a
project supplies its own chart is in Lisply-MCP's
[CORPUS.md](https://github.com/genworks/lisply-mcp/blob/devo/CORPUS.md).

## More

- [docs/SETUP.md](docs/SETUP.md): installing on your own machine, and the
  options of `./setup`
- [docs/CUSTOMIZING.md](docs/CUSTOMIZING.md): your own settings, icons,
  and a gentler frame for someone new to Emacs
- [docs/PROJECT_INSTRUCTIONS.md](docs/PROJECT_INSTRUCTIONS.md): standing
  instructions to paste into an agent's project
- [docs/FIRST_SESSION_TRANSCRIPT.md](docs/FIRST_SESSION_TRANSCRIPT.md): a
  real first session
- [windows-keybindings/README.md](windows-keybindings/README.md): CapsLock
  as Control on Windows, and keeping `C-n` and `C-w` away from the browser

## License

AGPL-3.0-or-later, © 2026 Gornskew Enterprises; see [LICENSE](LICENSE).
The vendored SLIME under `dot-files/emacs.d/sideloaded/slime-v2.28/` is
third-party and keeps its own terms; see [its
LOCAL-CHANGES.md](dot-files/emacs.d/sideloaded/slime-v2.28/LOCAL-CHANGES.md).
