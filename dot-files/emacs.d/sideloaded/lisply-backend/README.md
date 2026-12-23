<!--
Copyright © 2026 Gornskew Enterprises

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as
published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version.  Distributed WITHOUT
ANY WARRANTY; see <https://www.gnu.org/licenses/agpl-3.0.html>.
-->

# lisply-backend: let AI agents work in your running Emacs

This Emacs package lets an AI agent evaluate Emacs Lisp in the Emacs you
are using. The agent sees the same files, buffers and agenda as you do.
The package also gives it bounded helpers for reading, searching and
editing files, and short guides that tell it how to behave in an Emacs it
shares with a person.

## Safety first

**Whoever can reach the port can run any code in your Emacs, with your
privileges.** That is what the package is for, and nothing in it limits
what the code may do. So:

- `M-x lisply-enable-host-server` listens on `127.0.0.1` only, after a
  warning. Keep it there.
- Other programs on the same machine can reach that port too. To admit
  only those that know a secret, see [A shared secret](#a-shared-secret).
- To limit what an agent can touch, run Emacs in a container or on a
  machine of its own, holding only what the agent may touch.

## Lisply, and the middleware

The package answers **Lisply**, a small protocol of HTTP and JSON for
evaluating code in a running Lisp and asking what else it offers. The
protocol is [described
here](https://github.com/genworks/lisply-mcp/blob/devo/BACKEND-REQS.md).
Emacs is one of the Lisps that answer it;
[Gendl](https://gitlab.common-lisp.net/gendl/gendl), in Common Lisp, is
another.

AI agents speak [MCP](https://modelcontextprotocol.org) instead, so a
middleware normally stands between the agent and Emacs.
[lisply-mcp](https://github.com/genworks/lisply-mcp) is the default one.
It is written in JavaScript, but nothing here depends on that: you are
free to replace it with another in the language of your choice. The
protocol description covers what a middleware does as well.

## Installing

You need Emacs 29.1 or later. The one dependency is `simple-httpd` 1.8 or
later, from NonGNU ELPA or MELPA. This package is not in the package archives yet, so
install it from its repository:

```elisp
(package-install 'simple-httpd)
(package-vc-install "https://github.com/genworks/lisply-backend")
```

or from a clone:

```elisp
(add-to-list 'load-path "/path/to/lisply-backend/")
(require 'lisply-backend)
```

Then `M-x lisply-enable-host-server`. It listens on port 7080
(`emacs-lisply-port`). `M-x emacs-lisply-stop-server` stops it, and
`M-x emacs-lisply-server-status` says whether it is running.

To connect an agent with lisply-mcp (this needs Node.js; the last command
is Claude Code's, and other MCP clients take the same `node ...`):

```bash
git clone https://github.com/genworks/lisply-mcp
(cd lisply-mcp/scripts && npm ci --omit=dev)
claude mcp add emacs -- node "$PWD/lisply-mcp/scripts/mcp-wrapper.js" \
  --server-name emacs --backend-host 127.0.0.1 --http-host-port 7080
```

[Readymax](https://github.com/gornskew/readymax) and
[Readymacs](https://github.com/genworks/readymacs) are complete Emacs
setups that carry this package, ready to run in a container.

## What it answers

| Path | What it does |
|------|--------------|
| `/lisply/ping-lisp` | answers `pong` |
| `/lisply/lisp-eval` | evaluates the first form in the posted `code`, and answers with the result and what it printed |
| `/lisply/tools/list` | lists the tools: `ping_lisp`, `lisp_eval`, and `lisply_search` when something is indexed |
| `/lisply/instructions` | the text every agent is given as it connects |
| `/lisply/docs/list`, `/lisply/docs/<id>` | the guides |
| `/lisply/lisply-search` | searches the index |
| `/lisply/specs`, `/lisply/resources/list`, `/lisply/prompts/list` | the address of this backend; two empty lists |

You can try it without any agent:

```bash
curl http://127.0.0.1:7080/lisply/ping-lisp
curl http://127.0.0.1:7080/lisply/lisp-eval \
  -H "Content-Type: application/json" -d '{"code": "(+ 1 2 3)"}'
```

The second answers `{"success":true,"result":"6","stdout":""}`. A form
that fails answers `"success":null` and an `error`.

Emacs does one thing at a time, so a form that waits, prompts or loops
stops Emacs for you and for every agent. Payloads that start a child
process without a time limit are refused for that reason, and the guides
explain the rest.

## The guides

- [INSTRUCTIONS.md](INSTRUCTIONS.md) is handed to every agent as it
  connects.
- [PRIMER.md](PRIMER.md), served as `primer`, is the short guide to read
  before the first edit.
- [CLAUDE.md](CLAUDE.md), served as `claude-md`, is the reference behind
  it.

They are plain text about Emacs, meant for any agent. In Emacs,
`(lisply-help)` lists the helpers they describe.

## A shared secret

When a secret is set, every path except `ping-lisp` answers only a request
that carries it in the `X-Lisply-Secret` header, and 403 to any other. The
first of these that is set is used:

1. the variable `emacs-lisply-secret`;
2. the environment variable `GENDL_LISPLY_SECRET`;
3. the first line of the file named by `GENDL_LISPLY_SECRET_FILE`.

(Gendl reads the same two environment variables.) A changed secret takes
effect at the next request. If the file is named but cannot be read, every
request is refused. lisply-mcp sends the secret when started with
`--admin-secret-file FILE --admin-secret-header X-Lisply-Secret`.

## Search

Search is optional, and the agent is not told of it until something is
indexed. To index some source trees, name them in
`~/.emacs.d/lisply/lisply-search-config.sexp`:

```elisp
(:lisply-search-config
 (:sources ((:name "my-library"
             :entries ((:root "~/src/my-library" :repo "my-library"))))))
```

and evaluate `(lisply-search-build-index)`. Ready-made corpora can be put
in a directory named by the environment variable `LISPLY_SEARCH_CORPORA`;
their format is lisply-mcp's
[CORPUS.md](https://github.com/genworks/lisply-mcp/blob/devo/CORPUS.md).

## Carrying this package in an Emacs distribution

Carry an exact copy, and keep your own additions outside it:

- `tools/vendor DIRECTORY` copies the committed files of this repository
  into DIRECTORY, and writes the commit to `DIRECTORY.version` beside it.
  `tools/vendor --check DIRECTORY` says whether the copy still matches.
- To add a page of your own to a guide, set `emacs-lisply-docs` and
  `emacs-lisply-instructions`. Each document is a list of files, joined
  in order.
- `lisply-search-services-path`, `lisply-search-index-path`,
  `lisply-search-source-directory`, `lisply-gendl-rooms-function`,
  `lisply-gendl-default-room` and `lisply-gendl-secret-file` hold what
  depends on where things are.

## Tests

`tools/test` byte-compiles a copy of the package and runs every test in a
batch Emacs with no other configuration. It needs `simple-httpd`; name its
directory in `SIMPLE_HTTPD_DIR` if it is not under `~/.emacs.d/elpa/`.

## License

AGPL-3.0-or-later; see [LICENSE](LICENSE). Each file names its copyright
holder.
