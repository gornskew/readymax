## 12. Here in the ready room

What the sections above leave open, answered for Readymax.

**The guard on shell edits.**  The Claude Code hook a Basilisk yard
installs refuses to read or edit workspace files through the shell.

**SLIME and Swank (section 9).**  The Gendl rooms run Swank; their ports
are in the `*dashboard*` buffer's SWANK section:
`(slime-connect "bridge" 4200)`.

**Working on the backend (section 10).**  The running daemon loads the
copy of Readymax baked into the image (`/home/emacs-user/skewed-emacs/`),
not the git checkout in the workspace, and the next image build replaces
it: do not edit it to make a change last.  In the checkout,
`dot-files/emacs.d/sideloaded/lisply-backend/` is an exact copy of the
`lisply-backend` repository, brought up to date with that repository's
`tools/vendor`; `lisply-backend.version` beside it names the commit.
Edit that repository, never the copy.  What belongs to Readymax is in
`dot-files/emacs.d/etc/lisply-config.el` and `etc/lisply/`: the settings,
these added pages, and the search configuration.

**What `lisply_search` searches (section 11).**  Gendl/GDL source and
documentation, this console's own configuration, and the Genworks
training material.  Search before writing `define-object` code,
explaining a GDL concept, or debugging GDL.  It comes in three tiers:

1. **The baked index.**  `etc/lisply/lisply-search-config.sexp` lists
   `readymax` (this repository) and `gendl`, a fallback for standalone
   use.  `docker/build` builds the index into the image; no private
   repository is cloned for it.
2. **Project corpora.**  Each project builds its own with the reference
   indexer (`lisply-index`, on the path in every Readymax image) and
   ships it in its image under the `lisply.corpus` label (Gendl:
   `/opt/gendl/lisply-corpus/gendl.sexp`).  A Basilisk yard copies them
   out of the images aboard into the corpora directory.
3. **Workspace corpora.**  Built at raise from the mounted workspace (the
   live demos, the training material, internal applications on internal
   ships) and written into the same directory.

A corpus replaces a same-named baked source, so aboard a ship the Gendl
corpus is the Gendl actually flying.

`genworks-learn` (the training material) walks through the concepts in
order and suits a newcomer; `gendl` is the engine's own source and
documentation:

```
lisply_search(query="define-object first example", sources=["genworks-learn"], k=3)
```

**What may be indexed.**  The baked index ships in a public Docker Hub
image, so an image build indexes the `:public` sources only
(`LISPLY_INDEX_DISTRIBUTION=all`, or `lisply-search-build-index` by hand,
indexes everything present).  The training material is public (it is
served at genworks.dev under the AGPL); internal applications are not,
and reach a console only as workspace corpora on internal ships.
Minified files and vendored static trees are excluded
(`:exclude-paths`).  A source that cannot be fetched at build time is
skipped with a `SOURCE MISSING` line; the build fails only if no index
results (or with `--strict-index`).
