;;; lisply-search.el --- Search indexed source and documentation  -*- lexical-binding: t; -*-

;; Copyright © 2026 Genworks
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:
;;
;; Plist-native search system for documentation and source code: the
;; lisply_search tool.  It was written for Gendl and knows its forms.
;; Build-time index generation and runtime search in a single file.
;;
;; Index format uses keyword keys throughout for idiomatic Elisp:
;;   (:version 4
;;    :generated-at "2026-..."
;;    :config (:sources ... :extensions ...)
;;    :files [(:source :gendl :path "..." :snippets [...]) ...])
;;
;; Version 4 (2026-09-10): snippets are cut at top-level form boundaries
;; in Lisp-family files and at headings in Markdown/Org, packed up to the
;; configured size, instead of blind 24-line windows that started
;; mid-form.  Older indexes (1-3) still load; the runtime ranking below
;; does not depend on the chunking.
;;
;; A snippet is capped by characters regardless of its line count
;; (2026-09-14): the chunker respects its character budget line by line,
;; so the only way past it was a single line longer than the budget -- a
;; minified asset, a one-line data file -- and one such line (a 15 KB
;; v4-shims.min.css) topped a ranking with nothing readable in it.
;; Minified files and vendored static trees are also kept out of the
;; index by the config's :exclude-paths.
;;
;; Ranking is lexical: an inverted term index over the snippets, scored
;; by IDF-weighted term coverage, term density, verbatim phrase hits
;; (hyphenated query tokens such as `hidden-objects'), whether the
;; snippet DEFINES a queried name, and whether the file name carries one.
;;
;; Semantic and hybrid ranking (2026-11-14): `search_mode' semantic ranks
;; snippets by meaning, hybrid fuses that ranking with the lexical one
;; (reciprocal-rank fusion).  Both need two things the deployment
;; provides: an embedding server (`lisply-search-embed-url', the key in
;; the file `lisply-search-embed-key-file') to embed the query, and an
;; embeddings companion beside each corpus, built from that corpus by
;; the same model (lisply-mcp CORPUS.md, section 7).  The companion is
;; int8, scored in fixnum arithmetic: a first pass over the leading
;; dimensions of every row, then the best rows rescored at full width.
;; When the server does not answer, or a corpus has no current
;; companion, the search is answered lexically, as it always was: the
;; response's `search_mode' says which ranking was used, the outage is
;; logged once, and the server is not asked again for a while.  An
;; unknown `search_mode' is still answered lexically with a warning.
;; Lexical stays the default (`lisply-search-default-search-mode').
;;
;; The search results go to AI clients, and the companion is built from
;; the corpus text, so a deployment embeds only corpora that may go to
;; cloud AI.  CORPUS.md says so, and the reference indexer refuses an
;; :internal corpus.
;;
;; Symbol prefix: lisply-search-- (avoiding global collisions)

;;; Code:

(require 'cl-lib)
(require 'subr-x)
;; Loaded here, not where they are used: the request binds url's special
;; variables (url-http-attempt-keepalives among them), which a
;; lexical-binding file would otherwise bind lexically.
(require 'url)
(require 'url-http)

;;;; ============================================================
;;;; Customization
;;;; ============================================================

(defgroup lisply-search nil
  "lisply_search: search of indexed source and documentation."
  :group 'tools)

(defcustom lisply-search-services-path
  (locate-user-emacs-file "lisply/lisply-search-config.sexp")
  "Path to the file carrying the `:lisply-search-config' plist: what to
index, needed only to build an index.  README.md shows a small one.

The variable's name is kept for callers that set it; it once held more
than the search configuration."
  :type 'string
  :group 'lisply-search)

(defcustom lisply-search-index-path
  (locate-user-emacs-file "lisply/lisply-search-index.sexp")
  "Path to this Emacs's own index file, which `lisply-search-build-index'
writes."
  :type 'string
  :group 'lisply-search)

(defcustom lisply-search-source-directory nil
  "The directory a relative :root in the search configuration is under.
Nil means the directory of `lisply-search-services-path'."
  :type '(choice (const :tag "Beside the configuration" nil) directory)
  :group 'lisply-search)

(defvar lisply-search-corpus-description nil
  "What the index holds, in a phrase for the lisply_search tool's
description, or nil.  Set it before lisply-backend.el is loaded.")

(defcustom lisply-search-corpora-directory
  (or (getenv "LISPLY_SEARCH_CORPORA") "/lisply/corpora")
  "Directory of corpus files put there for this Emacs to search.
Every *.sexp there is a Lisply corpus (lisply-mcp CORPUS.md).  They are
loaded beside this Emacs's own index, and a corpus here REPLACES a
same-named source in that index: the corpus of the library actually
running outranks an older copy.  Set from
LISPLY_SEARCH_CORPORA; a missing directory means no extra corpora.
Embeddings companions for those corpora live in its `embeddings'
subdirectory (lisply-mcp CORPUS.md, section 7)."
  :type 'string
  :group 'lisply-search)

(defcustom lisply-search-default-search-mode
  (or (getenv "LISPLY_SEARCH_MODE") "lexical")
  "The ranking for a request that names no search_mode: lexical,
semantic or hybrid.  Set from LISPLY_SEARCH_MODE.  Semantic and hybrid
need `lisply-search-embed-url' and a current embeddings companion for the
corpus; without them a search is answered lexically."
  :type 'string
  :group 'lisply-search)

(defcustom lisply-search-embed-url (getenv "LISPLY_EMBED_URL")
  "The embedding server that embeds queries for semantic and hybrid
search: the full URL of an OpenAI-style embeddings endpoint (its
/v1/embeddings).  Set from LISPLY_EMBED_URL; nil means keyword search
only.  The deployment names the server; nothing here knows one."
  :type '(choice (const :tag "None" nil) string)
  :group 'lisply-search)

(defcustom lisply-search-embed-key-file (getenv "LISPLY_EMBED_KEY_FILE")
  "File holding the embedding server's bearer key, or nil for none.  Set
from LISPLY_EMBED_KEY_FILE.  The key is read at each request and never
logged; keep it in a mounted secret file, not in the environment."
  :type '(choice (const :tag "None" nil) file)
  :group 'lisply-search)

(defcustom lisply-search-embed-timeout 2
  "Seconds to wait for the embedding server before searching by keyword.
The wait blocks this Emacs, so keep it short: a server that is not there
(a laptop off its home network) costs this much once per
`lisply-search-embed-retry-seconds'."
  :type 'number
  :group 'lisply-search)

(defcustom lisply-search-embed-retry-seconds 300
  "After the embedding server fails, search by keyword for this long
before asking it again."
  :type 'number
  :group 'lisply-search)

;;;; ============================================================
;;;; Constants
;;;; ============================================================

(defconst lisply-search--index-version 4
  "Index format version. Increment when format changes.")

(defconst lisply-search--supported-index-versions '(1 2 3 4)
  "Index versions the runtime can load.")

(defconst lisply-search--max-file-bytes (* 1024 1024)
  "Skip files larger than this.")

(defconst lisply-search--default-snippet-lines 24)
(defconst lisply-search--default-snippet-chars 1200)
(defconst lisply-search--default-k 8)
(defconst lisply-search--default-max-tokens 512)
(defconst lisply-search--default-match-mode :all)
(defconst lisply-search--default-any-max-candidates nil)

(defconst lisply-search--header-segment-min-lines 8
  "A leading comment block at least this long (a licence header) is
indexed as its own chunk rather than merged into the first form.")

(defconst lisply-search--stopwords
  '("a" "an" "and" "are" "as" "at" "be" "by" "can" "could" "did" "do"
    "does" "for" "from" "has" "have" "how" "if" "in" "into" "is" "it"
    "its" "of" "on" "or" "our" "should" "than" "that" "the" "their"
    "then" "there" "these" "this" "to" "via" "was" "we" "what" "when"
    "where" "which" "while" "will" "with" "would" "you" "your")
  "Query words that carry no signal in a code corpus.  Dropped from the
term list unless nothing else remains.")

(defconst lisply-search--default-extensions
  '(".lisp" ".lsp" ".cl" ".gdl" ".gendl" ".asd" ".sexp" ".isc"
    ".md" ".markdown" ".org" ".txt" ".rst"
    ".el" ".js" ".ts" ".json" ".yml" ".yaml" ".html" ".css"))

(defconst lisply-search--language-extensions
  '((:lisp ".lisp" ".lsp" ".cl" ".asd" ".el")
    (:gendl ".gendl")
    (:gdl ".gdl" ".gendl" ".lisp" ".lsp" ".cl")
    (:markdown ".md" ".markdown" ".org" ".rst")))

(defconst lisply-search--default-ignore-dirs
  '(".git" "node_modules" "dist" "build" "vendor" "target" ".cache" "logs" "tmp" "docker"))

;;;; ============================================================
;;;; Runtime State
;;;; ============================================================

(defvar lisply-search--cache nil
  "Cached index: (:path PATH :mtime MTIME :index INDEX :snippet-map HASH
:snippet-count N).")

;;;; ============================================================
;;;; Utilities
;;;; ============================================================

(defun lisply-search--log (fmt &rest args)
  "Log message with FMT and ARGS."
  (apply #'message (concat "[lisply-search] " fmt) args))

(defun lisply-search--read-sexp-file (path)
  "Read a single s-expression from PATH, or nil if not found.
The file is decoded as UTF-8 whatever the locale: the index is written
that way (`lisply-search--write-sexp-file'), and left to detection a
locale-less daemon read a 23 MB index as raw bytes, so every snippet
came back unibyte -- lengths in bytes, and © or box-drawing art
handed to the client as octal escapes (2026-09-14)."
  (when (file-exists-p path)
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8-unix))
        (insert-file-contents path))
      (goto-char (point-min))
      (read (current-buffer)))))

(defun lisply-search--write-sexp-file (sexp path)
  "Write SEXP to PATH as UTF-8, unabridged.
Pinning the coding system means a build in a locale-less container
(Docker, CI) writes the same bytes as a developer's Emacs, and the
reader above can decode them without guessing."
  (let ((coding-system-for-write 'utf-8-unix))
    (with-temp-file path
      (set-buffer-multibyte t)
      (let ((print-length nil)
            (print-level nil)
            (print-escape-multibyte nil)
            (print-escape-nonascii nil))
        (prin1 sexp (current-buffer))))))

(defun lisply-search--pget (plist key &optional default)
  "Get KEY from PLIST, returning DEFAULT if missing or nil.
Note: Cannot distinguish between nil value and missing key."
  (let ((val (plist-get plist key)))
    (if val val default)))

(defun lisply-search--normalize-path (path)
  "Normalize PATH separators to forward slashes."
  (replace-regexp-in-string "\\\\" "/" path))

(defun lisply-search--file-ext (path)
  "Return lowercase file extension including dot."
  (downcase (or (file-name-extension path t) "")))

(defun lisply-search--to-list (thing)
  "Coerce THING to list (handle vectors)."
  (cond ((vectorp thing) (append thing nil))
        ((listp thing) thing)
        (t nil)))

(defun lisply-search--to-vector (list)
  "Convert LIST to vector, or empty vector if nil."
  (if list (vconcat list) []))


;;;; ============================================================
;;;; Config Handling (lisply-search-config.sexp)
;;;; ============================================================

(defun lisply-search--read-config ()
  "Read the search config from `lisply-search-services-path'.
Returns plist: (:sources ... :extensions ... :ignore-dirs ...).  The
top-level key is `:lisply-search-config'."
  (let* ((services (lisply-search--read-sexp-file lisply-search-services-path))
         (cfg (plist-get services :lisply-search-config)))
    (when cfg
      ;; Pass through as-is: the config file already uses plists
      cfg)))

(defun lisply-search--config-sources (config)
  "Extract sources from CONFIG as a flat list of entry plists.
Each entry carries :name :root :repo :repo-root :repo-url, plus the
optional :sparse (paths for a sparse checkout when the corpus is one
directory of a larger repo), :subdirs (the directories under :root that
make up the corpus -- the scan is limited to them, and they double as
the sparse checkout when no :sparse is given) and :branch (overriding
the build's default branch for that clone).

A source's :distribution, :public (the default) or :internal, says
whether it may be baked into a distributed image.  An :internal source
exists for an Emacs that has the sources mounted and is never
indexed for a :public build (2026-09-14: the training material is
public, the rest of the private apps repository is not, and an index
inside a Docker Hub image must never carry the latter)."
  (let ((sources (lisply-search--pget config :sources)))
    (mapcan
     (lambda (source)
       (cl-destructuring-bind (&key name entries distribution &allow-other-keys) source
         (mapcar
          (lambda (entry)
            (cl-destructuring-bind (&key root repo repo-root repo-url sparse branch subdirs
                                         &allow-other-keys)
                entry
              (let* ((base (or lisply-search-source-directory
                               (file-name-directory lisply-search-services-path)))
                     (abs-root (if (and root (not (file-name-absolute-p root)))
                                   (expand-file-name root base)
                                 root))
                     (abs-repo-root (if (and repo-root (not (file-name-absolute-p repo-root)))
                                        (expand-file-name repo-root base)
                                      (or repo-root abs-root)))
                     (subdirs (lisply-search--to-list subdirs))
                     (root-in-repo (and abs-root abs-repo-root
                                        (file-relative-name abs-root abs-repo-root)))
                     (sparse (or (lisply-search--to-list sparse)
                                 (mapcar (lambda (d)
                                           (if (member root-in-repo '(nil "." ""))
                                               d
                                             (concat (file-name-as-directory root-in-repo) d)))
                                         subdirs))))
                (list :name (intern (concat ":" name))  ; keyword-ify
                      :root abs-root
                      :repo repo
                      :repo-root abs-repo-root
                      :repo-url repo-url
                      :sparse sparse
                      :subdirs subdirs
                      :branch branch
                      :distribution (or distribution :public)))))
          entries)))
     sources)))

(defun lisply-search--sources-for-distribution (sources distribution)
  "The SOURCES an index built for DISTRIBUTION may carry.
DISTRIBUTION :all keeps every source; :public keeps only those whose
:distribution is :public and logs each one left out.  Any other value
is treated as :public: the safe reading of a build that did not say."
  (if (eq distribution :all)
      sources
    (cl-remove-if-not
     (lambda (s)
       (or (eq (plist-get s :distribution) :public)
           (progn
             (lisply-search--log "INTERNAL source left out of the %s index: %s (%s)"
                                 distribution (plist-get s :name) (plist-get s :root))
             nil)))
     sources)))

(defun lisply-search--config-extensions (config &optional language)
  "Get allowed extensions for LANGUAGE from CONFIG, or default."
  (let* ((exts (lisply-search--pget config :extensions))
         (lang-key (and language (if (keywordp language) language
                                   (intern (concat ":" (downcase (format "%s" language)))))))
         (lang-exts (and lang-key (plist-get exts lang-key))))
    (or lang-exts
        (plist-get exts :default)
        lisply-search--default-extensions)))

(defun lisply-search--config-ignore-dirs (config)
  "Get ignore-dirs list from CONFIG."
  (or (lisply-search--pget config :ignore-dirs)
      lisply-search--default-ignore-dirs))

(defun lisply-search--config-exclude-paths (config)
  "Get exclude-paths patterns from CONFIG."
  (lisply-search--to-list (lisply-search--pget config :exclude-paths)))


;;;; ============================================================
;;;; File Scanning
;;;; ============================================================

(defun lisply-search--path-excluded-p (path excludes)
  "Check if PATH matches any pattern in EXCLUDES."
  (cl-some (lambda (pattern)
             (let ((normalized (lisply-search--normalize-path pattern)))
               (if (string-match-p "[*?]" normalized)
                   (string-match-p (wildcard-to-regexp normalized)
                                   (lisply-search--normalize-path path))
                 (string-prefix-p normalized (lisply-search--normalize-path path)))))
           excludes))

(defun lisply-search--list-files (root extensions ignore-dirs excludes)
  "Recursively list files under ROOT matching EXTENSIONS.
Skip IGNORE-DIRS and paths matching EXCLUDES patterns."
  (let (results)
    (when (file-exists-p root)
      (dolist (entry (directory-files root t "\\`[^.]"))
        (cond
         ((file-directory-p entry)
          (unless (member (file-name-nondirectory entry) ignore-dirs)
            (setq results (nconc results
                                 (lisply-search--list-files
                                  entry extensions ignore-dirs excludes)))))
         ((and (file-regular-p entry)
               ;; `file-name-extension' strips a backup suffix, so
               ;; ui.lisp~ would pass as .lisp: editor backups and
               ;; autosaves are never corpus (CORPUS.md, section 2).
               (not (string-suffix-p "~" entry))
               (not (string-match-p "\\`#.*#\\'" (file-name-nondirectory entry)))
               (member (lisply-search--file-ext entry) extensions)
               (not (lisply-search--path-excluded-p entry excludes)))
          (push entry results)))))
    results))

(defun lisply-search--guess-language (path)
  "Guess language keyword from PATH extension."
  (let ((ext (lisply-search--file-ext path)))
    (cond
     ((member ext (cdr (assq :lisp lisply-search--language-extensions))) :lisp)
     ((member ext (cdr (assq :gendl lisply-search--language-extensions))) :gendl)
     ((member ext (cdr (assq :gdl lisply-search--language-extensions))) :gdl)
     ((member ext (cdr (assq :markdown lisply-search--language-extensions))) :markdown)
     (t nil))))

;;;; ============================================================
;;;; Snippet Extraction
;;;; ============================================================
;;
;; A file becomes a sequence of chunks.  Where the file has a structure
;; we understand -- top-level forms in Lisp (a `(' in column 0), headings
;; in Markdown and Org -- chunks begin at those boundaries and adjacent
;; small forms are packed together up to the configured size, so a hit
;; is a whole define-object or a whole section, not the tail of one and
;; the head of the next.  A form larger than the budget is split into
;; fixed windows.  Files with no recognised structure get fixed windows.

(defun lisply-search--chunk-boundaries (lines language ext)
  "Return the ascending line indices in LINES where a chunk may begin.
LANGUAGE is the guessed language keyword, EXT the lowercase extension."
  (let ((rx (cond ((memq language '(:lisp :gendl :gdl)) "\\`(")
                  ((string= ext ".org") "\\`\\*+ ")
                  ((member ext '(".md" ".markdown")) "\\`#+ ")
                  (t nil)))
        (i 0)
        out)
    (when rx
      (dolist (line lines)
        (when (string-match-p rx line)
          (push i out))
        (setq i (1+ i))))
    (nreverse out)))

(defun lisply-search--fixed-windows (lv start end max-lines max-chars)
  "Cut lines START..END (exclusive) of vector LV into fixed windows.
Each window holds at most MAX-LINES lines and about MAX-CHARS
characters; a window cut short by the character budget is followed by a
window starting at the first line it left out, so no line of the file
goes unindexed.  Returns a list of (:start S :end E :lines L) plists."
  (let ((pos start)
        out)
    (while (< pos end)
      (let* ((limit (min end (+ pos max-lines)))
             (len 0)
             (kept 0))
        (cl-loop for i from pos below limit
                 for next = (+ len (length (aref lv i)) 1)
                 do (if (and (> next max-chars) (> kept 0))
                        (cl-return)
                      (setq len next
                            kept (1+ kept))))
        (push (list :start pos
                    :end (+ pos kept -1)
                    :lines (append (cl-subseq lv pos (+ pos kept)) nil))
              out)
        (setq pos (+ pos kept))))
    (nreverse out)))

(defun lisply-search--extract-snippets (lines max-lines max-chars &optional boundaries)
  "Split LINES into snippet chunks of at most MAX-LINES and about MAX-CHARS.
With BOUNDARIES (ascending line indices from
`lisply-search--chunk-boundaries'), chunks begin only at a boundary:
consecutive segments are packed while they fit, an oversized segment is
cut into fixed windows, and a leading segment of at least
`lisply-search--header-segment-min-lines' lines (a licence header)
stands alone.  Without BOUNDARIES the whole file is cut into fixed
windows.  Returns a list of (:start S :end E :lines L) plists with
0-based inclusive line numbers."
  (let* ((lv (vconcat lines))
         (total (length lv)))
    (if (or (null boundaries) (zerop total))
        (lisply-search--fixed-windows lv 0 total max-lines max-chars)
      (let* ((starts (if (zerop (car boundaries)) boundaries (cons 0 boundaries)))
             (segments (cl-loop for (s . rest) on starts
                                collect (cons s (if rest (car rest) total))))
             (first-is-header (and (not (zerop (car boundaries)))
                                   (>= (car boundaries)
                                       lisply-search--header-segment-min-lines)))
             (cur-start nil) (cur-end nil) (cur-chars 0)
             (first t)
             out)
        (cl-flet ((seg-chars (s e)
                    (let ((n 0))
                      (cl-loop for i from s below e
                               do (cl-incf n (1+ (length (aref lv i)))))
                      n))
                  (flush ()
                    (when cur-start
                      (push (list :start cur-start
                                  :end (1- cur-end)
                                  :lines (append (cl-subseq lv cur-start cur-end) nil))
                            out)
                      (setq cur-start nil cur-end nil cur-chars 0))))
          (dolist (seg segments)
            (let* ((s (car seg)) (e (cdr seg))
                   (n (- e s))
                   (c (seg-chars s e)))
              (cond
               ((or (> n max-lines) (> c max-chars))
                (flush)
                (dolist (w (lisply-search--fixed-windows lv s e max-lines max-chars))
                  (push w out)))
               ((and cur-start
                     (<= (+ (- cur-end cur-start) n) max-lines)
                     (<= (+ cur-chars c) max-chars))
                (setq cur-end e
                      cur-chars (+ cur-chars c)))
               (t
                (flush)
                (setq cur-start s cur-end e cur-chars c)))
              (when (and first first-is-header)
                (flush))
              (setq first nil)))
          (flush))
        (nreverse out)))))

(defun lisply-search--find-section-heading (lines start-line path)
  "Find nearest markdown/org heading above START-LINE in LINES."
  (let ((ext (lisply-search--file-ext path)))
    (when (member ext '(".md" ".markdown" ".org" ".rst"))
      (cl-loop for i from start-line downto (max 0 (- start-line 50))
               for line = (nth i lines)
               when (and (string= ext ".org")
                         (string-match "^\\*+\\s-+\\(.+\\)$" line))
               return (string-trim (match-string 1 line))
               when (and (not (string= ext ".org"))
                         (string-match "^#+\\s-+\\(.+\\)$" line))
               return (string-trim (match-string 1 line))))))

(defun lisply-search--cap-text (text max-chars)
  "TEXT cut to at most MAX-CHARS characters.
The chunker keeps every chunk within its character budget line by
line, so the only text that arrives here over budget is a single line
longer than the whole budget: a minified asset, a one-line data file.
Such a line is stored truncated -- a snippet is a few hundred
characters of context, and a 15 KB one-liner is a hit with nothing to
read in it."
  (if (and max-chars (> (length text) max-chars))
      (substring text 0 max-chars)
    text))

(defun lisply-search--extract-file-snippets (path max-lines max-chars)
  "Extract snippets from file at PATH.
Each snippet holds at most MAX-LINES lines and MAX-CHARS characters;
the character cap holds whatever the line count (see
`lisply-search--cap-text')."
  (with-temp-buffer
    (insert-file-contents path)
    (let* ((all-lines (split-string (buffer-string) "\n" nil))
           (language (lisply-search--guess-language path))
           (boundaries (lisply-search--chunk-boundaries
                        all-lines language (lisply-search--file-ext path)))
           (raw-snippets (lisply-search--extract-snippets
                          all-lines max-lines max-chars boundaries)))
      (mapcar
       (lambda (snip)
         (cl-destructuring-bind (&key lines start end) snip
           (let* ((text (lisply-search--cap-text (string-join lines "\n") max-chars))
                  (lines (split-string text "\n"))
                  (preview (or (cl-find-if (lambda (l) (> (length (string-trim l)) 0)) lines) "")))
             (list :start-line start
                   :end-line end
                   :snippet text
                   :preview (string-trim preview)
                   :section (lisply-search--find-section-heading all-lines start path)
                   :language language
                   :terms (lisply-search--to-vector
                           (delete-dups (lisply-search--extract-terms text)))))))
       raw-snippets))))


;;;; ============================================================
;;;; Index Building
;;;; ============================================================

(defun lisply-search--build-file-entry (source-info path config)
  "Build index entry for PATH from SOURCE-INFO using CONFIG."
  (cl-destructuring-bind (&key name repo repo-root &allow-other-keys) source-info
    (let* ((attrs (file-attributes path))
           (size (file-attribute-size attrs))
           (language (lisply-search--guess-language path))
           (preextract (lisply-search--pget config :preextract-snippets))
           (max-lines (or (lisply-search--pget config :preextract-max-lines)
                          lisply-search--default-snippet-lines))
           (max-chars (or (lisply-search--pget config :preextract-max-chars)
                          lisply-search--default-snippet-chars))
           (snippets (when (and preextract size (< size lisply-search--max-file-bytes))
                       (lisply-search--extract-file-snippets path max-lines max-chars))))
      (list :source name
            :path (lisply-search--normalize-path path)
            :repo repo
            :repo-root repo-root
            :language language
            :mtime (format-time-string "%Y-%m-%dT%H:%M:%SZ"
                                       (file-attribute-modification-time attrs) t)
            :snippets (when snippets (lisply-search--to-vector snippets))))))

(defun lisply-search--compute-checksum (file-entries)
  "Compute simple checksum from FILE-ENTRIES."
  (let ((count (length file-entries))
        (total-size 0))
    (dolist (entry file-entries)
      (let ((path (plist-get entry :path)))
        (when (and path (file-exists-p path))
          (cl-incf total-size (or (file-attribute-size (file-attributes path)) 0)))))
    (format "%d-%d" count total-size)))

(defun lisply-search--source-files (source extensions ignore-dirs excludes)
  "The files of SOURCE to index: those under its :root, or under each of
its :subdirs when it names some.  A missing root or subdirectory is
logged and yields nothing."
  (let* ((root (plist-get source :root))
         (subdirs (plist-get source :subdirs))
         (roots (if subdirs
                    (mapcar (lambda (d) (expand-file-name d root)) subdirs)
                  (list root)))
         files)
    (dolist (r roots)
      (if (not (file-exists-p r))
          (lisply-search--log "WARNING: Source %s missing: %s"
                              (if subdirs "subdirectory" "root") r)
        (setq files (nconc files (lisply-search--list-files r extensions ignore-dirs excludes)))))
    files))

(defun lisply-search-build-index (&optional distribution)
  "Build search index from the lisply-search-config.sexp sources.
DISTRIBUTION is :all (the default here: every source present on the
host is indexed, for an Emacs that has the sources mounted) or
:public (only sources marked for distribution, for an image)."
  (interactive)
  (let* ((config (lisply-search--read-config))
         (distribution (or distribution :all))
         (sources (lisply-search--sources-for-distribution
                   (lisply-search--config-sources config) distribution))
         (extensions (lisply-search--config-extensions config))
         (ignore-dirs (lisply-search--config-ignore-dirs config))
         (excludes (lisply-search--config-exclude-paths config))
         entries)
    (unless sources
      (error "lisply-search: no sources configured under :lisply-search-config in %s"
             lisply-search-services-path))
    ;; Scan each source
    (dolist (source sources)
      (dolist (path (lisply-search--source-files source extensions ignore-dirs excludes))
        (push (lisply-search--build-file-entry source path config) entries)))
    (when (null entries)
      (error "lisply-search: nothing to index -- every configured source root is missing"))
    ;; Build index plist
    (let* ((files (nreverse entries))
           (index (list :version lisply-search--index-version
                        :generated-at (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t)
                        :distribution distribution
                        :checksum (lisply-search--compute-checksum files)
                        :config config
                        :files (lisply-search--to-vector files))))
      ;; Write index
      (lisply-search--write-sexp-file index lisply-search-index-path)
      (lisply-search--log "Index written: %s (%d files, %d snippets)"
                          lisply-search-index-path (length files)
                          (cl-reduce #'+ files
                                     :key (lambda (f) (length (plist-get f :snippets)))
                                     :initial-value 0))
      index)))


;;;; ============================================================
;;;; Clone Support (for image builds, where no source is present yet)
;;;; ============================================================

(defun lisply-search--git (dir &rest args)
  "Run git with ARGS (in DIR when non-nil), logging to *lisply-search-clone*.
Returns the exit status."
  (apply #'process-file "git" nil "*lisply-search-clone*" t
         (append (when dir (list "-C" dir)) args)))

(defun lisply-search--clone-entry (source-info branch)
  "Make the :root of SOURCE-INFO exist, cloning its :repo-url if needed.
The clone lands in :repo-root -- the repository's own directory, which
may be an ancestor of :root -- so a corpus that is one directory of a
larger repository can be fetched as a sparse checkout of just that
directory (:sparse, a list of paths).  An entry's own :branch overrides
BRANCH, which defaults to master.  Returns non-nil when :root exists
afterwards."
  (let* ((root (plist-get source-info :root))
         (repo-root (or (plist-get source-info :repo-root) root))
         (repo-url (plist-get source-info :repo-url))
         (sparse (plist-get source-info :sparse))
         (branch (or (plist-get source-info :branch) branch "master")))
    (cond
     ((or (null root) (string-empty-p root))
      (lisply-search--log "Skip clone: no root path")
      nil)
     ((file-exists-p root)
      (lisply-search--log "Exists, skip clone: %s" root)
      t)
     ((or (null repo-url) (string-empty-p repo-url))
      (lisply-search--log "SOURCE MISSING (local-only, no repo-url): %s" root)
      nil)
     ((and sparse (file-exists-p repo-root))
      ;; The repository is already here but not our directory: widen it.
      (lisply-search--log "Widening sparse checkout %s by %s" repo-root sparse)
      (apply #'lisply-search--git repo-root "sparse-checkout" "add" sparse)
      (if (file-exists-p root)
          (progn (lisply-search--log "Sparse checkout widened: %s" root) t)
        (lisply-search--log "SOURCE MISSING after widening: %s" root)
        nil))
     (t
      (lisply-search--log "Cloning %s -> %s (branch: %s%s)" repo-url repo-root branch
                          (if sparse (format ", sparse: %s" sparse) ""))
      (make-directory (file-name-directory (directory-file-name repo-root)) t)
      (let ((exit (apply #'lisply-search--git nil
                         (append (list "clone" "--depth" "1" "--branch" branch)
                                 (when sparse (list "--filter=blob:none" "--sparse"))
                                 (list repo-url repo-root)))))
        (when (and sparse (integerp exit) (zerop exit))
          (setq exit (apply #'lisply-search--git repo-root "sparse-checkout" "set" sparse)))
        (cond
         ((not (and (integerp exit) (zerop exit)))
          (lisply-search--log "Clone FAILED: %s (exit %s)" repo-root exit)
          nil)
         ((file-exists-p root)
          (lisply-search--log "Clone succeeded: %s" root)
          t)
         (t
          (lisply-search--log "Clone landed but SOURCE MISSING inside it: %s" root)
          nil)))))))

(defun lisply-search--clone-all-sources (config branch &optional sources)
  "Make every source in CONFIG present, cloning where needed.
SOURCES, when given, is the subset to make present (the sources of one
distribution); otherwise every configured source.  Returns the list of
source roots still missing afterwards; nil means every source is
present."
  (let ((sources (or sources (lisply-search--config-sources config)))
        missing)
    (if (null sources)
        (progn
          (lisply-search--log "No sources configured, nothing to clone")
          nil)
      (dolist (source sources)
        (unless (lisply-search--clone-entry source branch)
          (push (plist-get source :root) missing)))
      (setq missing (nreverse missing))
      (lisply-search--log "Source summary: %d configured, %d present, %d missing%s"
                          (length sources)
                          (- (length sources) (length missing))
                          (length missing)
                          (if missing (format " -- %s" (string-join missing ", ")) ""))
      missing)))

(defun lisply-search-build-index-with-clone (&optional branch strict distribution)
  "Clone corpora as needed, then build the index from every source present.
BRANCH is the default git branch for clones (master); an entry's own
:branch wins.  A repository already present is used as it is.

DISTRIBUTION is :public (the default, and what an image build must
use: sources marked :internal are neither cloned nor indexed) or :all
(every source, for an index built on a host that holds the internal
corpora).  The environment variable LISPLY_INDEX_DISTRIBUTION
(\"public\" or \"all\") sets it when the argument is nil.

A source that cannot be fetched is logged as SOURCE MISSING and
skipped, and the index is still built from the rest: a partial corpus
beats none.  (From 2026-08-20 to 2026-09-09 every shipped Emacs image
carried no index at all, because one corpus repository had gone away
and a failed clone used to skip the whole build -- silently, since the
build step still exited 0.)  When STRICT is non-nil, or the environment
variable LISPLY_INDEX_STRICT is \"true\", a missing source is an error
instead, so a CI build cannot go green with a short corpus."
  (interactive)
  (let* ((config (lisply-search--read-config))
         (strict (or strict (equal (getenv "LISPLY_INDEX_STRICT") "true")))
         (distribution (or distribution
                           (if (equal (getenv "LISPLY_INDEX_DISTRIBUTION") "all") :all :public))))
    (if (not config)
        (error "lisply-search: no config found at %s" lisply-search-services-path)
      (let* ((sources (lisply-search--sources-for-distribution
                       (lisply-search--config-sources config) distribution))
             (missing (lisply-search--clone-all-sources config branch sources)))
        (lisply-search--log "Building the %s index" distribution)
        (when missing
          (lisply-search--log "SOURCE MISSING: %s" (string-join missing ", ")))
        (if (and missing strict)
            (error "lisply-search: %d source(s) missing in strict mode: %s"
                   (length missing) (string-join missing ", "))
          (lisply-search-build-index distribution))))))


;;;; ============================================================
;;;; Runtime: Index Loading & Caching
;;;; ============================================================

(defun lisply-search--validate-index (index)
  "Validate INDEX format. Return error string or nil if valid."
  (cond
   ((null index) "Index is nil")
   ((not (plist-get index :version)) "Index missing :version")
   ((not (memq (plist-get index :version) lisply-search--supported-index-versions))
    (format "Index version unsupported: %s (expected one of %s)"
            (plist-get index :version)
            lisply-search--supported-index-versions))
   ((not (plist-get index :files)) "Index missing :files")
   (t nil)))

(defun lisply-search--build-snippet-map (index)
  "Build inverted term index from INDEX.
Returns hash-table: term -> list of (:snippet S :file F :source SRC :entry E)."
  (let ((snippet-map (make-hash-table :test 'equal))
        (files (lisply-search--to-list (plist-get index :files))))
    (dolist (file-entry files)
      (cl-destructuring-bind (&key path source snippets &allow-other-keys) file-entry
        (dolist (snippet (lisply-search--to-list snippets))
          (let ((snippet-plist snippet))
            (cl-destructuring-bind (&key ((:snippet snippet-text)) terms &allow-other-keys) snippet-plist
              (let* ((text (or snippet-text ""))
                     ;; Use pre-computed terms (v3+) or fall back to extraction (v2)
                     (term-list (or (lisply-search--to-list terms)
                                    (lisply-search--extract-terms text)))
                     (candidate (list :snippet snippet-plist
                                      :file path
                                      :source source
                                      :entry file-entry)))
                (dolist (term term-list)
                  (push candidate (gethash term snippet-map)))))))))
    snippet-map))

(defun lisply-search--count-snippets (index)
  "Total number of snippets in INDEX."
  (cl-reduce #'+ (lisply-search--to-list (plist-get index :files))
             :key (lambda (f) (length (plist-get f :snippets)))
             :initial-value 0))

(defun lisply-search-available-p ()
  "Non-nil when there is something to search: an index or a corpus."
  (and (lisply-search--index-files) t))

(defun lisply-search--index-files ()
  "The index files to load, in order: the baked index (when it exists)
and then every *.sexp in `lisply-search-corpora-directory', sorted.
Returns a list of (PATH . MTIME); the list is the cache key."
  (let ((paths (append (when (file-exists-p lisply-search-index-path)
                         (list lisply-search-index-path))
                       (when (and lisply-search-corpora-directory
                                  (file-directory-p lisply-search-corpora-directory))
                         (sort (directory-files lisply-search-corpora-directory t "\\.sexp\\'")
                               #'string<)))))
    (mapcar (lambda (p) (cons p (file-attribute-modification-time (file-attributes p))))
            paths)))

(defun lisply-search--read-index-file (path)
  "Read and validate the index at PATH; nil (logged) when it is unusable."
  (let ((index (condition-case err
                   (lisply-search--read-sexp-file path)
                 (error (lisply-search--log "WARNING: %s: %s" path (error-message-string err)) nil))))
    (when index
      (let ((err (lisply-search--validate-index index)))
        (when err
          (lisply-search--log "WARNING: %s: %s" path err)
          (setq index nil))))
    index))

(defun lisply-search--merge-indexes (loaded)
  "Merge LOADED, a list of (PATH . INDEX) in load order, into one index plist.
The first entry is this Emacs's own (baked) index when there is one; the
rest are corpora from the corpora directory.  A corpus's sources
replace same-named sources of the baked index (lisply-mcp CORPUS.md,
section 5); corpora do not override each other.  A corpus identical to
one already loaded -- the same :corpus and :checksum, as when two
services carry the same library -- is loaded once: twice, every
hit came back twice (2026-11-14).  The merged plist carries the baked
index's :config (or the first corpus's), a :corpora list describing
every file loaded, and :corpus-indexes, the (PATH . INDEX) of each
corpus kept."
  (let* ((baked-p (and loaded (equal (caar loaded) lisply-search-index-path)))
         (baked (and baked-p (cdar loaded)))
         (corpora (let (seen kept)
                    (dolist (entry (if baked-p (cdr loaded) loaded))
                      (let* ((index (cdr entry))
                             (id (and (plist-get index :checksum)
                                      (list (plist-get index :corpus) (plist-get index :checksum)))))
                        (if (and id (member id seen))
                            (lisply-search--log "%s: the same corpus as one already loaded (%s, checksum %s); skipped"
                                                (car entry) (car id) (cadr id))
                          (when id (push id seen))
                          (push entry kept))))
                    (nreverse kept)))
         (corpus-sources nil)
         (files nil)
         (descriptions nil))
    (dolist (entry corpora)
      (dolist (f (lisply-search--to-list (plist-get (cdr entry) :files)))
        (cl-pushnew (plist-get f :source) corpus-sources)))
    (when baked
      (dolist (f (lisply-search--to-list (plist-get baked :files)))
        (unless (memq (plist-get f :source) corpus-sources)
          (push f files)))
      (push (list :file lisply-search-index-path :corpus "baked"
                  :generated-at (plist-get baked :generated-at)
                  :distribution (plist-get baked :distribution))
            descriptions))
    (dolist (entry corpora)
      (let ((index (cdr entry)))
        (dolist (f (lisply-search--to-list (plist-get index :files)))
          (push f files))
        (push (list :file (car entry)
                    :corpus (or (plist-get index :corpus)
                                (file-name-base (car entry)))
                    :generated-at (plist-get index :generated-at)
                    :distribution (plist-get index :distribution))
              descriptions)))
    (list :version lisply-search--index-version
          :config (plist-get (or baked (cdar loaded)) :config)
          :corpora (nreverse descriptions)
          :corpus-indexes corpora
          :files (lisply-search--to-vector (nreverse files)))))

(defun lisply-search--load-index ()
  "Load and cache the index: the baked index merged with every corpus in
`lisply-search-corpora-directory'.  Reloads when any file's
modification time changes.  Returns the cache plist, or nil when
nothing loadable exists."
  (let ((key (lisply-search--index-files)))
    (if (and lisply-search--cache
             (equal (plist-get lisply-search--cache :key) key))
        lisply-search--cache
      (let* ((loaded (delq nil
                           (mapcar (lambda (pm)
                                     (let ((index (lisply-search--read-index-file (car pm))))
                                       (and index (cons (car pm) index))))
                                   key)))
             (index (and loaded (lisply-search--merge-indexes loaded))))
        (when index
          (lisply-search--log "Index loaded: %d file(s) -- %s"
                              (length loaded)
                              (mapconcat (lambda (d) (format "%s" (plist-get d :corpus)))
                                         (plist-get index :corpora) ", ")))
        (setq lisply-search--cache
              (when index
                (list :key key
                      :path lisply-search-index-path
                      :index index
                      :config (plist-get index :config)
                      :corpora (plist-get index :corpora)
                      :corpus-indexes (plist-get index :corpus-indexes)
                      ;; The sources actually loaded: a :public build
                      ;; leaves :internal ones out, and a corpus from
                      ;; the directory may have replaced a baked one.
                      :present-sources
                      (let (names)
                        (dolist (f (lisply-search--to-list (plist-get index :files)))
                          (cl-pushnew (plist-get f :source) names))
                        (nreverse names))
                      :snippet-map (lisply-search--build-snippet-map index)
                      :snippet-count (lisply-search--count-snippets index))))
        lisply-search--cache))))


;;;; ============================================================
;;;; Search Logic
;;;; ============================================================

(defun lisply-search--extract-terms (text)
  "Extract search terms from TEXT. Returns list of lowercase terms."
  (let* ((lower (downcase (format "%s" text)))
         (parts (split-string lower "[^a-z0-9_]+" t)))
    (cl-remove-if (lambda (term) (< (length term) 2)) parts)))

(defun lisply-search--query-terms (query)
  "Split QUERY into (TERMS . PHRASES).
TERMS are the index terms of the query with stopwords removed (kept when
nothing else remains).  PHRASES are the whitespace-separated tokens that
contain a hyphen -- `hidden-objects', `base-html-page' -- which the
index cannot see as units and which are matched verbatim at scoring
time."
  (let* ((all (delete-dups (lisply-search--extract-terms query)))
         (kept (cl-remove-if (lambda (term) (member term lisply-search--stopwords)) all))
         (terms (or kept all))
         (tokens (split-string (downcase query) "[][ \t\n\r\"',()]+" t))
         (phrases (delete-dups
                   (cl-remove-if-not (lambda (tok)
                                       (and (>= (length tok) 3)
                                            (string-match-p "[a-z0-9]-[a-z0-9]" tok)))
                                     tokens))))
    (cons terms phrases)))

(defun lisply-search--count-term-occurrences (text term)
  "Count occurrences of TERM in TEXT."
  (let ((count 0) (start 0) (needle (regexp-quote term)))
    (while (string-match needle text start)
      (cl-incf count)
      (setq start (match-end 0)))
    count))

(defun lisply-search--idf-table (terms snippet-map total)
  "Return an alist (TERM . IDF) for TERMS over SNIPPET-MAP of TOTAL snippets.
A term with no postings gets nil, so it neither helps nor hurts."
  (mapcar (lambda (term)
            (let ((df (length (gethash term snippet-map))))
              (cons term (when (> df 0)
                           (log (1+ (/ (float (max total 1)) (1+ df))))))))
          terms))

(defun lisply-search--name-regexp (name)
  "Regexp matching NAME as a whole identifier in downcased text."
  (concat "\\(?:\\`\\|[^a-z0-9_-]\\)" (regexp-quote name) "\\(?:[^a-z0-9_-]\\|\\'\\)"))

(defun lisply-search--defines-p (text names)
  "Non-nil when TEXT (downcased) contains a definition of one of NAMES:
a `(def...' form whose defined name is that identifier."
  (cl-some (lambda (name)
             (string-match-p (concat "(def[a-z*-]*[ \t]+\\(?:([ \t]*\\)?"
                                     (regexp-quote name)
                                     "\\(?:[^a-z0-9_-]\\|\\'\\)")
                             text))
           names))

(defun lisply-search--score-candidate (candidate terms phrases idfs)
  "Score CANDIDATE for TERMS and PHRASES using the IDFS alist.  Returns 0.0-1.0.
The score weighs IDF-weighted coverage of the query terms (0.55), term
density (0.15), verbatim phrase hits (0.15), whether the snippet defines
a queried name (0.10, half that for a matching section heading) and
whether the file name carries one (0.05)."
  (let* ((snippet (plist-get candidate :snippet))
         (text (downcase (or (plist-get snippet :snippet) "")))
         (section (downcase (or (plist-get snippet :section) "")))
         (file (or (plist-get candidate :file) ""))
         (fname (downcase (file-name-nondirectory file)))
         (idf-total 0.0)
         (idf-hit 0.0)
         (total-matches 0))
    (dolist (term terms)
      (let ((w (cdr (assoc term idfs))))
        (when w
          (let ((occ (lisply-search--count-term-occurrences text term)))
            (cl-incf idf-total w)
            (when (> occ 0)
              (cl-incf idf-hit w)
              (cl-incf total-matches occ))))))
    (let* ((coverage (if (> idf-total 0.0) (/ idf-hit idf-total) 0.0))
           (density (min 1.0 (/ (float total-matches) 8.0)))
           (phrase (if phrases
                       (/ (float (cl-count-if
                                  (lambda (p) (string-match-p (regexp-quote p) text))
                                  phrases))
                          (length phrases))
                     0.0))
           (names (append phrases terms))
           (definition (cond ((lisply-search--defines-p text names) 1.0)
                             ((and (> (length section) 0)
                                   (cl-some (lambda (n) (string-match-p (regexp-quote n) section))
                                            names))
                              0.5)
                             (t 0.0)))
           (path (if (cl-some (lambda (n) (string-match-p (regexp-quote n) fname)) names)
                     1.0 0.0)))
      (min 1.0 (+ (* 0.55 coverage)
                  (* 0.15 density)
                  (* 0.15 phrase)
                  (* 0.10 definition)
                  (* 0.05 path))))))

(defun lisply-search--display-path (candidate)
  "The path of CANDIDATE as reported in hits: relative to its repo root."
  (let* ((file (plist-get candidate :file))
         (repo-root (plist-get (plist-get candidate :entry) :repo-root)))
    (lisply-search--normalize-path
     (if repo-root (file-relative-name file repo-root) file))))

(defun lisply-search--glob-to-regexp (glob)
  "Regexp for GLOB anchored at the start: `**' spans directories, `*' and
`?' stay within one path component."
  (let ((i 0) (n (length glob)) (out "\\`"))
    (while (< i n)
      (let ((c (aref glob i)))
        (cond
         ((and (eq c ?*) (< (1+ i) n) (eq (aref glob (1+ i)) ?*))
          (setq out (concat out ".*") i (+ i 2)))
         ((eq c ?*) (setq out (concat out "[^/]*") i (1+ i)))
         ((eq c ??) (setq out (concat out "[^/]") i (1+ i)))
         (t (setq out (concat out (regexp-quote (string c))) i (1+ i))))))
    out))

(defun lisply-search--path-filter-p (candidate filters)
  "Non-nil when CANDIDATE's path passes FILTERS (nil FILTERS pass everything).
A filter with `*' or `?' is a glob against the repo-relative path; any
other filter is a prefix of the repo-relative path or of the absolute
one."
  (or (null filters)
      (let ((rel (lisply-search--display-path candidate))
            (abs (lisply-search--normalize-path (or (plist-get candidate :file) ""))))
        (cl-some (lambda (f)
                   (let ((f (lisply-search--normalize-path f)))
                     (if (string-match-p "[*?]" f)
                         (string-match-p (lisply-search--glob-to-regexp f) rel)
                       (or (string-prefix-p f rel) (string-prefix-p f abs)))))
                 filters))))

(defun lisply-search--candidate-matches-p (candidate sources extensions excludes &optional path-filters)
  "Return non-nil if CANDIDATE passes SOURCES, EXTENSIONS, EXCLUDES and
PATH-FILTERS."
  (cl-destructuring-bind (&key file source &allow-other-keys) candidate
    (and file
         (or (null sources) (memq source sources))
         (member (lisply-search--file-ext file) extensions)
         (not (lisply-search--path-excluded-p file excludes))
         (lisply-search--path-filter-p candidate path-filters))))

(defun lisply-search--filter-candidates (snippet-map terms sources extensions excludes match-mode any-max-candidates &optional path-filters)
  "Get matching candidates from SNIPPET-MAP for TERMS.
Filter by SOURCES, EXTENSIONS, EXCLUDES and PATH-FILTERS.  MATCH-MODE is
:all or :any."
  (let* ((terms (delete-dups terms)))
    (cond
     ((or (null terms) (null snippet-map)) nil)
     ((eq match-mode :any)
      ;; OR semantics: union of term hits, optionally capped.
      (let* ((seen (make-hash-table :test 'eq))
             (count 0)
             (term-lists
              (delq nil
                    (mapcar (lambda (term)
                              (let ((lst (gethash term snippet-map)))
                                (when lst
                                  (list term lst (length lst)))))
                            terms)))
             (sorted (sort term-lists (lambda (a b) (< (nth 2 a) (nth 2 b)))))
             candidates)
        (catch 'done
          (dolist (pair sorted)
            (dolist (candidate (nth 1 pair))
              (unless (gethash candidate seen)
                (when (lisply-search--candidate-matches-p candidate sources extensions excludes path-filters)
                  (puthash candidate t seen)
                  (push candidate candidates)
                  (when any-max-candidates
                    (setq count (1+ count))
                    (when (>= count any-max-candidates)
                      (throw 'done nil))))))))
        (nreverse candidates)))
     (t
      ;; AND semantics: intersect rarest term postings first.  A term
      ;; with no postings anywhere makes the intersection empty.
      (let* ((term-lists
              (mapcar (lambda (term)
                        (let ((lst (gethash term snippet-map)))
                          (list term lst (length lst))))
                      terms)))
        (unless (cl-some (lambda (tl) (null (nth 1 tl))) term-lists)
          (let* ((sorted (sort term-lists (lambda (a b) (< (nth 2 a) (nth 2 b)))))
                 (seed (nth 1 (car sorted)))
                 (candidate-set (make-hash-table :test 'eq))
                 results)
            (dolist (candidate seed)
              (when (lisply-search--candidate-matches-p candidate sources extensions excludes path-filters)
                (puthash candidate t candidate-set)))
            (dolist (pair (cdr sorted))
              (let ((present (make-hash-table :test 'eq)))
                (dolist (candidate (nth 1 pair))
                  (when (gethash candidate candidate-set)
                    (puthash candidate t present)))
                (setq candidate-set present)))
            (maphash (lambda (candidate _)
                       (push candidate results))
                     candidate-set)
            (nreverse results))))))))

(defun lisply-search--first-match-line (lines terms phrases)
  "Index of the first line in LINES containing a phrase or term, or nil."
  (let ((names (append phrases terms))
        (i 0)
        found)
    (while (and (not found) lines)
      (let ((l (downcase (car lines))))
        (when (cl-some (lambda (n) (string-match-p (regexp-quote n) l)) names)
          (setq found i)))
      (setq i (1+ i) lines (cdr lines)))
    found))

(defun lisply-search--format-hit (candidate score terms phrases index include-metadata max-chars)
  "Format CANDIDATE with SCORE as search hit number INDEX.
The snippet is excerpted around the first line that matches the query
when it is longer than MAX-CHARS; `:match-line' and
`:excerpt-start-line' say where (1-based, absolute in the file)."
  (cl-destructuring-bind (&key snippet &allow-other-keys) candidate
    (cl-destructuring-bind (&key repo &allow-other-keys) (plist-get candidate :entry)
      (cl-destructuring-bind (&key start-line end-line preview language section &allow-other-keys) snippet
        (let* ((text (or (plist-get snippet :snippet) ""))
               (lines (split-string text "\n"))
               (match-idx (lisply-search--first-match-line lines terms phrases))
               (start (1+ (or start-line 0)))
               (excerpt-start-idx (if (and match-idx max-chars (> (length text) max-chars))
                                      (max 0 (- match-idx 2))
                                    0))
               (excerpt (if (zerop excerpt-start-idx)
                            text
                          (string-join (nthcdr excerpt-start-idx lines) "\n")))
               (excerpt (if (and max-chars (> (length excerpt) max-chars))
                            (substring excerpt 0 max-chars)
                          excerpt)))
          (list :id (format "hit-%03d" index)
                :score (/ (fround (* score 1000.0)) 1000.0)
                :source (plist-get candidate :source)
                :repo repo
                :path (lisply-search--display-path candidate)
                :start-line start
                :end-line (1+ (or end-line 0))
                :match-line (when match-idx (+ start match-idx))
                :excerpt-start-line (+ start excerpt-start-idx)
                :snippet excerpt
                :preview (if match-idx
                             (string-trim (nth match-idx lines))
                           (or preview ""))
                :metadata (when include-metadata
                            (list :language language
                                  :section section
                                  :tags (lisply-search--to-vector
                                         (cl-subseq terms 0 (min 8 (length terms))))))))))))


;;;; ============================================================
;;;; Semantic Ranking (embeddings companions, lisply-mcp CORPUS.md section 7)
;;;; ============================================================

(defconst lisply-search--embed-companion-version 1
  "The embeddings companion format this file reads.")

(defconst lisply-search--embed-prefix-dims 256
  "Leading dimensions scored for every row in the first pass.  Embedding
models trained for truncation (Matryoshka) rank nearly as well on their
leading dimensions as on all of them: on a 9,397-snippet Gendl corpus,
the first 256 of 1024 with the best 100 rescored at full width kept
recall@10 at 0.995, the same as a full-width int8 scan, in a quarter of
the time.")

(defconst lisply-search--embed-rescore 100
  "Rows per corpus rescored at full width after the first pass.")

(defconst lisply-search--embed-query-scale 2048
  "A unit query vector enters integer arithmetic as round(q * this).")

(defconst lisply-search--embed-user-agent "lisply-search"
  "The User-Agent of a query sent to the embedding server.")

(defconst lisply-search--fusion-k 60
  "Reciprocal-rank fusion constant: rank R in one ranking scores 1/(K+R).")

(defconst lisply-search--fusion-depth 50
  "How far down each ranking hybrid fusion reads, and how many hits a
semantic ranking gathers.")

(defvar lisply-search--embed-cache nil
  "The loaded embeddings companions: (:key KEY :companions LIST).")

(defvar lisply-search--embed-down-until 0
  "Until this time (a `float-time'), do not ask the embedding server.")

(defvar lisply-search--embed-outage nil
  "Why the embedding server last failed, while it is failing; nil when it
answers.  The outage is logged when this goes from nil to a reason.")

;;; The kernels: fixnum arithmetic over a unibyte string of int8 rows.
;;; The companion's signed bytes are flipped to offset binary (XOR 128)
;;; when loaded, so `aref' gives B = V + 128 and a dot product is
;;; sum(B * Q) - 128 * sum(Q), with no sign test in the inner loop.

(defun lisply-search--embed-prepare (blob dims rows prefix)
  "Turn BLOB's signed bytes into offset binary in place, and return a
vector of each row's norm over its first PREFIX dimensions.  BLOB is a
unibyte string of ROWS x DIMS signed bytes, row-major."
  (let ((norms (make-vector rows 1.0))
        (n (* dims rows))
        (i 0)
        (off 0))
    (while (< i n)
      (aset blob i (logxor (aref blob i) 128))
      (setq i (1+ i)))
    (dotimes (r rows)
      (let ((acc 0) (j 0))
        (while (< j prefix)
          (let ((v (- (aref blob (+ off j)) 128)))
            (setq acc (+ acc (* v v))))
          (setq j (1+ j)))
        (aset norms r (sqrt (float (max acc 1)))))
      (setq off (+ off dims)))
    norms))

(defun lisply-search--embed-scan (blob dims rows q n)
  "The dot product of Q's first N components with the first N of every
row of BLOB (offset binary, ROWS x DIMS), as a vector of integers."
  (let ((scores (make-vector rows 0))
        (qsum 0)
        (off 0)
        (j 0))
    (while (< j n)
      (setq qsum (+ qsum (aref q j))
            j (1+ j)))
    (setq qsum (* 128 qsum))
    (dotimes (r rows)
      (let ((acc 0) (j 0))
        (while (< j n)
          (setq acc (+ acc (* (aref blob (+ off j)) (aref q j)))
                j (1+ j)))
        (aset scores r (- acc qsum)))
      (setq off (+ off dims)))
    scores))

(defun lisply-search--embed-dot-row (blob dims row q)
  "The full-width dot product of Q with ROW of BLOB (offset binary)."
  (let ((off (* row dims))
        (acc 0)
        (qsum 0)
        (j 0))
    (while (< j dims)
      (let ((qj (aref q j)))
        (setq acc (+ acc (* (aref blob (+ off j)) qj))
              qsum (+ qsum qj)
              j (1+ j))))
    (- acc (* 128 qsum))))

;; Ten million multiplications a query: compile the kernels even when
;; this file is loaded as source (interpreted, the scan takes seconds).
(dolist (fn '(lisply-search--embed-prepare
              lisply-search--embed-scan
              lisply-search--embed-dot-row))
  (let ((def (symbol-function fn)))
    (unless (or (byte-code-function-p def) (subrp def))
      (byte-compile fn))))

;;; Companions

(defun lisply-search--embed-directory ()
  "The directory of embeddings companions: `embeddings' in the corpora directory."
  (and lisply-search-corpora-directory
       (expand-file-name "embeddings" lisply-search-corpora-directory)))

(defun lisply-search--embed-rows (index)
  "The snippets of corpus INDEX in companion row order -- its files in
order, each file's snippets in order -- as a vector of search candidates."
  (let (rows)
    (dolist (f (lisply-search--to-list (plist-get index :files)))
      (dolist (s (lisply-search--to-list (plist-get f :snippets)))
        (push (list :snippet s :file (plist-get f :path)
                    :source (plist-get f :source) :entry f)
              rows)))
    (vconcat (nreverse rows))))

(defun lisply-search--embed-read-blob (path)
  "The bytes of PATH as a unibyte string."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((coding-system-for-read 'binary))
      (insert-file-contents-literally path))
    (buffer-string)))

(defun lisply-search--embed-content-digest (candidates)
  "SHA-256 of exactly what a companion embeds for CANDIDATES (in row
order): each row's document text -- its path relative to the repo
root, a newline, its snippet -- as UTF-8 followed by one NUL byte.  The
reference indexer computes the same (CORPUS.md, section 7)."
  (secure-hash 'sha256
               (encode-coding-string
                (mapconcat (lambda (c)
                             (concat (lisply-search--display-path c) "\n"
                                     (or (plist-get (plist-get c :snippet) :snippet) "")
                                     "\0"))
                           candidates "")
                'utf-8)))

(defun lisply-search--embed-load-companion (index)
  "The embeddings companion of corpus INDEX: a plist whose :status is
\"current\" and which carries the vectors, or whose :status says why
there is none to use (\"none\", \"stale: ...\", ...).  A companion is used
only when it was built from this very text: its :content-sha256 is the
digest of the corpus's rows (`lisply-search--embed-content-digest'), so
a corpus rebuilt with the same text keeps its companion.  A companion
from before content digests is matched by the corpus's :checksum and
:generated-at instead.  Either way it has one row per snippet."
  (let* ((name (plist-get index :corpus))
         (dir (lisply-search--embed-directory))
         (header-file (and name dir (expand-file-name (concat name ".emb.sexp") dir)))
         (blob-file (and header-file (expand-file-name (concat name ".i8") dir)))
         (header (and header-file (file-exists-p header-file)
                      (condition-case nil
                          (lisply-search--read-sexp-file header-file)
                        (error nil))))
         (candidates (and header (lisply-search--embed-rows index)))
         (dims (plist-get header :dims))
         (rows (plist-get header :rows))
         (content (plist-get header :content-sha256))
         (status
          (cond
           ((not header) "none")
           ((not (eql (plist-get header :version) lisply-search--embed-companion-version))
            (format "unsupported companion version %s" (plist-get header :version)))
           ((not (eq (plist-get header :dtype) :int8))
            (format "unsupported dtype %s" (plist-get header :dtype)))
           ((not (and (natnump dims) (> dims 0) (natnump rows)
                      (= rows (length candidates))))
            "stale: the row count differs from the corpus's snippets")
           ((if content
                (not (equal content (lisply-search--embed-content-digest candidates)))
              (not (and (plist-get index :checksum)
                        (equal (plist-get header :corpus-checksum) (plist-get index :checksum))
                        (equal (plist-get header :corpus-generated-at) (plist-get index :generated-at)))))
            "stale: built from another version of the corpus")
           ((not (and (file-exists-p blob-file)
                      (= (file-attribute-size (file-attributes blob-file)) (* rows dims))))
            "the vectors are missing or the wrong size")
           (t "current"))))
    (if (not (equal status "current"))
        (list :corpus name :status status)
      (let ((blob (lisply-search--embed-read-blob blob-file))
            (prefix (min dims lisply-search--embed-prefix-dims)))
        (list :corpus name
              :status status
              :source (intern (concat ":" name))
              :model (plist-get header :model)
              :query-prefix (or (plist-get header :query-prefix) "")
              :dims dims
              :rows rows
              :scale (float (or (plist-get header :scale) 127))
              :prefix prefix
              :norms (lisply-search--embed-prepare blob dims rows prefix)
              :blob blob
              :candidates candidates)))))

(defun lisply-search--embed-state (cache)
  "The embeddings companions of the corpora in CACHE, loaded on first use
and kept until the index or a companion file changes."
  (let* ((dir (lisply-search--embed-directory))
         (key (cons (plist-get cache :key)
                    (and dir (file-directory-p dir)
                         (mapcar (lambda (p)
                                   (cons p (file-attribute-modification-time (file-attributes p))))
                                 (directory-files dir t "\\.\\(?:emb\\.sexp\\|i8\\)\\'"))))))
    (unless (and lisply-search--embed-cache
                 (equal (plist-get lisply-search--embed-cache :key) key))
      (let ((companions (mapcar (lambda (entry) (lisply-search--embed-load-companion (cdr entry)))
                                (plist-get cache :corpus-indexes))))
        (lisply-search--log "Embeddings: %s"
                            (if companions
                                (mapconcat (lambda (c) (format "%s %s" (plist-get c :corpus) (plist-get c :status)))
                                           companions ", ")
                              "no corpora"))
        (setq lisply-search--embed-cache (list :key key :companions companions))))
    (plist-get lisply-search--embed-cache :companions)))

;;; The query

(defun lisply-search--embed-ready-p ()
  "Non-nil when an embedding server is configured and not resting after a failure."
  (and (stringp lisply-search-embed-url)
       (not (string-empty-p lisply-search-embed-url))
       (>= (float-time) lisply-search--embed-down-until)))

(defun lisply-search--embed-key ()
  "The bearer key from `lisply-search-embed-key-file', or nil.  An empty
name counts as none: a deployment passes an unset variable through as
\"\", and `file-readable-p' of \"\" asks about the current directory."
  (let ((file lisply-search-embed-key-file))
    (and (stringp file)
         (not (string-empty-p file))
         (file-regular-p file)
         (file-readable-p file)
         (with-temp-buffer
           (insert-file-contents file)
           (string-trim (buffer-string))))))

(defun lisply-search--embed-request (text model)
  "Ask the embedding server for TEXT's vector; return it (a vector of
numbers) or signal an error.  Never prompts: with
`url-request-noninteractive' a 401 is an error, not a request for
credentials, and the wait is bounded by `lisply-search-embed-timeout'."
  (let* ((key (lisply-search--embed-key))
         (url-request-method "POST")
         (url-request-noninteractive t)
         (url-show-status nil)
         ;; A recognisable client, so the server's operator can tell a
         ;; search's queries from other load in the server's log.
         (url-user-agent lisply-search--embed-user-agent)
         ;; A fresh connection for every query (Ruling 207d): a reused
         ;; keep-alive connection once lost an answer the server had sent
         ;; (2026-11-16), and on a LAN a new one costs about a millisecond.
         (url-http-attempt-keepalives nil)
         (url-request-extra-headers
          (cons '("Content-Type" . "application/json")
                (and key (list (cons "Authorization" (concat "Bearer " key))))))
         (url-request-data (json-serialize (list (cons 'model (or model ""))
                                                 (cons 'input (vector text)))))
         (buffer (url-retrieve-synchronously lisply-search-embed-url t t
                                             lisply-search-embed-timeout)))
    (unless buffer
      (error "no answer within %s s" lisply-search-embed-timeout))
    (unwind-protect
        (with-current-buffer buffer
          (let ((status (bound-and-true-p url-http-response-status)))
            (unless (eql status 200)
              (error "HTTP status %s" status)))
          (goto-char (point-min))
          (unless (re-search-forward "\r?\n\r?\n" nil t)
            (error "no response body"))
          (let* ((json (json-parse-buffer :object-type 'alist :array-type 'array))
                 (data (cdr (assq 'data json)))
                 (vec (and (vectorp data) (> (length data) 0)
                           (cdr (assq 'embedding (aref data 0))))))
            (unless (and (vectorp vec) (> (length vec) 0))
              (error "no embedding in the answer"))
            vec))
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buffer)))))

(defun lisply-search--embed-unavailable (reason)
  "Note that the embedding server failed for REASON and return nil.  The
outage is logged once, when it begins, and the server is not asked
again for `lisply-search-embed-retry-seconds'."
  (unless lisply-search--embed-outage
    (lisply-search--log "embedding server unavailable (%s); searching by keyword until it answers"
                        reason))
  (setq lisply-search--embed-outage reason
        lisply-search--embed-down-until (+ (float-time) lisply-search-embed-retry-seconds))
  nil)

(defun lisply-search--embed-query (query prefix model)
  "QUERY, behind PREFIX, embedded by MODEL: a unit vector as integers
scaled by `lisply-search--embed-query-scale', or nil when the server
cannot be used now."
  (when (lisply-search--embed-ready-p)
    (condition-case err
        (let* ((vec (lisply-search--embed-request (concat prefix query) model))
               (norm (sqrt (cl-reduce #'+ vec :key (lambda (x) (* x x)))))
               (q (make-vector (length vec) 0)))
          (when (zerop norm)
            (error "a zero vector"))
          (dotimes (i (length vec))
            (aset q i (round (* lisply-search--embed-query-scale (/ (aref vec i) norm)))))
          (when lisply-search--embed-outage
            (lisply-search--log "embedding server answering again")
            (setq lisply-search--embed-outage nil))
          q)
      (error (lisply-search--embed-unavailable (error-message-string err))))))

;;; Ranking

(defun lisply-search--semantic-rank-companion (companion q extensions excludes path-filters)
  "Rank COMPANION's rows against the query vector Q: the first pass over
the leading dimensions, then the best rows that pass EXTENSIONS,
EXCLUDES and PATH-FILTERS rescored at full width.  Returns a list of
(SIMILARITY . CANDIDATE), the similarity an estimate of the cosine."
  (let* ((blob (plist-get companion :blob))
         (dims (plist-get companion :dims))
         (rows (plist-get companion :rows))
         (norms (plist-get companion :norms))
         (candidates (plist-get companion :candidates))
         (scale (* (plist-get companion :scale) lisply-search--embed-query-scale))
         (coarse (lisply-search--embed-scan blob dims rows q (plist-get companion :prefix)))
         (order nil)
         (picked nil)
         (count 0))
    (dotimes (r rows)
      (push (cons (/ (aref coarse r) (aref norms r)) r) order))
    (setq order (nreverse (sort order #'car-less-than-car)))
    (while (and order (< count lisply-search--embed-rescore))
      (let* ((r (cdar order))
             (c (aref candidates r)))
        (when (lisply-search--candidate-matches-p c (list (plist-get c :source))
                                                  extensions excludes path-filters)
          (push (cons (/ (lisply-search--embed-dot-row blob dims r q) scale) c) picked)
          (setq count (1+ count))))
      (setq order (cdr order)))
    picked))

(defun lisply-search--semantic-ranking (query cache sources extensions excludes path-filters limit)
  "Rank the snippets of SOURCES by meaning: a list of (SIMILARITY .
CANDIDATE), best first, at most LIMIT long, from the current companions
of CACHE's corpora, filtered by EXTENSIONS, EXCLUDES and PATH-FILTERS.
Returns :unavailable when no server is configured or answering, or no
searched corpus has a current companion."
  (if (not (lisply-search--embed-ready-p))
      :unavailable
    (let ((vectors nil)
          (ranked nil)
          (used nil))
      (dolist (c (lisply-search--embed-state cache))
        (when (and (equal (plist-get c :status) "current")
                   (memq (plist-get c :source) sources))
          (let* ((qkey (cons (plist-get c :query-prefix) (plist-get c :model)))
                 (q (if (assoc qkey vectors)
                        (cdr (assoc qkey vectors))
                      (let ((v (lisply-search--embed-query query (car qkey) (cdr qkey))))
                        (push (cons qkey v) vectors)
                        v))))
            (when (and q (= (length q) (plist-get c :dims)))
              (setq used t
                    ranked (nconc (lisply-search--semantic-rank-companion
                                   c q extensions excludes path-filters)
                                  ranked))))))
      (if (not used)
          :unavailable
        (let ((sorted (nreverse (sort ranked #'car-less-than-car))))
          (cl-subseq sorted 0 (min limit (length sorted))))))))

(defun lisply-search--fuse-rankings (lexical semantic)
  "Reciprocal-rank fusion of LEXICAL and SEMANTIC, each a list of
(SCORE . CANDIDATE) best first, each read `lisply-search--fusion-depth'
deep.  A snippet scores the sum of 1/(K + rank) over the rankings it
appears in (K is `lisply-search--fusion-k'), scaled so that first in
both is 1.  Returns (SCORE CANDIDATE SIMILARITY) lists, best first;
SIMILARITY is nil for a snippet only the lexical ranking found."
  (let ((table (make-hash-table :test 'eq))
        (cells nil)
        (top (/ 2.0 (+ lisply-search--fusion-k 1))))
    (dolist (ranking (list (cons nil lexical) (cons t semantic)))
      (let ((rank 0))
        (dolist (entry (cdr ranking))
          (when (< rank lisply-search--fusion-depth)
            (setq rank (1+ rank))
            (let* ((key (plist-get (cdr entry) :snippet))
                   (cell (or (gethash key table)
                             (let ((new (list 0.0 (cdr entry) nil)))
                               (puthash key new table)
                               (push new cells)
                               new))))
              (setcar cell (+ (car cell) (/ 1.0 (+ lisply-search--fusion-k rank))))
              (when (car ranking)
                (setcar (cddr cell) (car entry))))))))
    (dolist (cell cells)
      (setcar cell (/ (car cell) top)))
    (sort (nreverse cells)
          (lambda (a b)
            (or (> (car a) (car b))
                (and (= (car a) (car b))
                     (string< (lisply-search--display-path (cadr a))
                              (lisply-search--display-path (cadr b)))))))))

(defun lisply-search--parse-search-mode (mode)
  "MODE as :lexical, :semantic or :hybrid; nil when MODE is absent or
empty; the symbol `unknown' for anything else."
  (when mode
    (let ((name (string-remove-prefix ":" (downcase (format "%s" mode)))))
      (cond ((string-empty-p name) nil)
            ((member name '("lexical" "semantic" "hybrid")) (intern (concat ":" name)))
            (t 'unknown)))))

(defun lisply-search--corpora-report (cache companions)
  "CACHE's corpora for the response; with COMPANIONS loaded, each corpus
also says whether its embeddings are current, and why not."
  (lisply-search--to-vector
   (mapcar (lambda (d)
             (let ((c (and companions
                           (cl-find (plist-get d :corpus) companions
                                    :key (lambda (c) (plist-get c :corpus)) :test #'equal))))
               (append (list :corpus (plist-get d :corpus)
                             :generated-at (plist-get d :generated-at))
                       (and c (list :embeddings (plist-get c :status))))))
           (plist-get cache :corpora))))

;;;; ============================================================
;;;; Main Search API
;;;; ============================================================

(defun lisply-search (params)
  "Execute search with PARAMS plist.
PARAMS: (:query Q :k K :sources [S...] :language L :path-filters [P...]
:match-mode :all|:any :any-max-candidates N :max-snippet-tokens N
:search-mode lexical|semantic|hybrid :include-metadata BOOL).
Returns plist: (:query Q :search-mode M :match-mode M :match-fallback BOOL
:sources [S...] :corpora [C...] :hits [H...] :warning W).  The response's
:search-mode is the ranking actually used: semantic or hybrid asked for
when no embedding server answers, or no searched corpus has a current
embeddings companion, is answered lexically."
  (cl-destructuring-bind (&key query k max-snippet-tokens match-mode
                               any-max-candidates language sources
                               path-filters search-mode
                               include-metadata &allow-other-keys)
      params
    (let* ((k (or k lisply-search--default-k))
           (max-tokens (or max-snippet-tokens lisply-search--default-max-tokens))
           (explicit-mode match-mode)
           (match-mode (or match-mode lisply-search--default-match-mode))
           (any-max-candidates (or any-max-candidates lisply-search--default-any-max-candidates))
           (include-metadata (if (plist-member params :include-metadata)
                                 include-metadata
                               t))
           (requested-sources (lisply-search--to-list sources))
           (path-filters (cl-remove-if-not #'stringp (lisply-search--to-list path-filters)))
           ;; Load index
           (cache (lisply-search--load-index))
           (config (and cache (plist-get cache :config)))
           (snippet-map (and cache (plist-get cache :snippet-map)))
           (snippet-count (or (and cache (plist-get cache :snippet-count)) 0))
           (mode (lisply-search--parse-search-mode search-mode))
           warnings)
      (cond
       ((not cache)
        (list :error (format "No index: neither %s nor a corpus under %s"
                             lisply-search-index-path lisply-search-corpora-directory)))
       ((not snippet-map)
        (list :error "Index has no snippet map"))
       (t
        (when (eq mode 'unknown)
          (push (format "search_mode %s is not one of lexical, semantic, hybrid; answered lexically"
                        search-mode)
                warnings)
          (setq mode :lexical))
        (unless mode
          (setq mode (let ((default (lisply-search--parse-search-mode
                                     lisply-search-default-search-mode)))
                       (if (memq default '(:lexical :semantic :hybrid)) default :lexical))))
        ;; Determine which sources to search
        (let* ((all-sources (or (plist-get cache :present-sources)
                                (mapcar (lambda (s) (plist-get s :name))
                                        (lisply-search--config-sources config))))
               (requested (when requested-sources
                            (mapcar (lambda (s)
                                      (if (keywordp s) s
                                        (intern (concat ":" s))))
                                    requested-sources)))
               (matched (when requested
                          (cl-remove-if-not (lambda (s) (memq s all-sources))
                                            requested)))
               (unknown (when requested
                          (cl-remove-if (lambda (s) (memq s all-sources))
                                        requested)))
               (sources (if matched matched all-sources))
               (extensions (lisply-search--config-extensions config language))
               (excludes (lisply-search--config-exclude-paths config))
               (parsed (lisply-search--query-terms query))
               (terms (car parsed))
               (phrases (cdr parsed))
               (idfs (lisply-search--idf-table terms snippet-map snippet-count))
               (max-chars (* max-tokens 4))
               (fallback nil)
               ;; Meaning first: when it cannot be had, the search is
               ;; lexical, with nothing to say about it but search_mode.
               (semantic (when (memq mode '(:semantic :hybrid))
                           (lisply-search--semantic-ranking
                            query cache sources extensions excludes path-filters
                            (max k lisply-search--fusion-depth))))
               (effective (if (and (memq mode '(:semantic :hybrid))
                                   (not (eq semantic :unavailable)))
                              mode
                            :lexical)))
          (when unknown
            (push (format "Unknown sources ignored: %s"
                          (mapconcat (lambda (s) (substring (symbol-name s) 1))
                                     unknown ", "))
                  warnings))
          ;; Filter, score, rank
          (let* ((candidates (unless (eq effective :semantic)
                               (lisply-search--filter-candidates
                                snippet-map terms sources extensions excludes
                                match-mode any-max-candidates path-filters)))
                 (candidates (if (and (not (eq effective :semantic))
                                      (null candidates)
                                      (eq match-mode :all)
                                      (> (length terms) 1))
                                 ;; Nothing holds every term: rank by any term instead.
                                 (progn
                                   (setq fallback t
                                         match-mode :any)
                                   (push (format "no snippet contains every term (%s); ranked by any-term match instead"
                                                 (string-join terms ", "))
                                         warnings)
                                   (lisply-search--filter-candidates
                                    snippet-map terms sources extensions excludes
                                    :any any-max-candidates path-filters))
                               candidates))
                 (scored (mapcar (lambda (c)
                                   (cons (lisply-search--score-candidate c terms phrases idfs) c))
                                 candidates))
                 (sorted (sort scored (lambda (a b)
                                        (or (> (car a) (car b))
                                            (and (= (car a) (car b))
                                                 (string< (lisply-search--display-path (cdr a))
                                                          (lisply-search--display-path (cdr b))))))))
                 ;; (SCORE CANDIDATE SIMILARITY), best first.
                 (ranked (pcase effective
                           (:semantic (mapcar (lambda (e) (list (car e) (cdr e) (car e))) semantic))
                           (:hybrid (lisply-search--fuse-rankings sorted semantic))
                           (_ (mapcar (lambda (e) (list (car e) (cdr e) nil)) sorted))))
                 (top-k (cl-subseq ranked 0 (min k (length ranked))))
                 (final (cl-loop for (score c similarity) in top-k
                                 for i from 1
                                 collect (let ((hit (lisply-search--format-hit
                                                     c score terms phrases i include-metadata max-chars)))
                                           (if similarity
                                               (append hit (list :similarity
                                                                 (/ (fround (* similarity 1000.0)) 1000.0)))
                                             hit)))))
            (ignore explicit-mode)
            (list :query query
                  :search-mode effective
                  :match-mode match-mode
                  :match-fallback fallback
                  :terms (lisply-search--to-vector terms)
                  :phrases (lisply-search--to-vector phrases)
                  :sources (lisply-search--to-vector sources)
                  :corpora (lisply-search--corpora-report
                            cache (and (memq mode '(:semantic :hybrid))
                                       (plist-get lisply-search--embed-cache :companions)))
                  :total-candidates (if (eq effective :lexical) (length candidates) (length ranked))
                  :hits (lisply-search--to-vector final)
                  :warning (when warnings (string-join (nreverse warnings) "; "))
                  :known-sources (when unknown
                                   (lisply-search--to-vector all-sources))))))))))

;;;; ============================================================
;;;; HTTP Endpoint (when simple-httpd is loaded)
;;;; ============================================================

;; An index is also built where there is no simple-httpd, and nothing to
;; serve (an image build): the rest of this file must load without it.
(eval-and-compile
  (when (require 'simple-httpd nil t)
    (require 'lisply-http-setup)))

(defun lisply-search--plist-to-alist (plist)
  "Convert PLIST to alist with string keys for JSON."
  (let (result)
    (while plist
      (let* ((key (pop plist))
             (val (pop plist))
             ;; Convert :keyword-name to "keyword_name" for JSON compatibility
             (str-key (let ((raw (if (keywordp key)
                                     (substring (symbol-name key) 1)
                                   (format "%s" key))))
                        (replace-regexp-in-string "-" "_" raw))))
        (push (cons str-key
                    (cond
                     ((and (listp val) (keywordp (car val)))
                      (lisply-search--plist-to-alist val))
                     ((vectorp val)
                      (vconcat (mapcar (lambda (v)
                                         (if (and (listp v) (keywordp (car v)))
                                             (lisply-search--plist-to-alist v)
                                           v))
                                       val)))
                     (t val)))
              result)))
    (nreverse result)))

(defun lisply-search--json-get (json-input &rest keys)
  "The value of the first of KEYS present in the parsed JSON alist JSON-INPUT."
  (cl-some (lambda (key) (cdr (assoc key json-input))) keys))

(defun lisply-search--serve-http-query (json-input)
  "Answer one lisply_search HTTP request whose parsed JSON body is JSON-INPUT."
  (let* ((query (and json-input (cdr (assoc 'query json-input)))))
    (if (not (and query (stringp query) (not (string-empty-p query))))
        (emacs-lisply-send-response '(("error" . "Missing required parameter: query")))
      (condition-case err
          (let* ((raw-match (lisply-search--json-get json-input 'match_mode 'match-mode))
                 (raw-any-max (lisply-search--json-get json-input 'any_max_candidates 'any-max-candidates))
                 (raw-filters (lisply-search--json-get json-input 'path_filters 'path-filters))
                 (raw-search-mode (lisply-search--json-get json-input 'search_mode 'search-mode))
                 (match-mode (cond
                              ((or (eq raw-match :all) (equal raw-match "all")) :all)
                              ((or (eq raw-match :any) (equal raw-match "any")) :any)
                              (t nil)))
                 (any-max-candidates (cond
                                      ((numberp raw-any-max) raw-any-max)
                                      ((and (stringp raw-any-max)
                                            (string-match-p "\\`[0-9]+\\'" raw-any-max))
                                       (string-to-number raw-any-max))
                                      (t nil)))
                 (path-filters (cond ((stringp raw-filters) (list raw-filters))
                                     (t (lisply-search--to-list raw-filters))))
                 (params (list :query query
                               :k (cdr (assoc 'k json-input))
                               :sources (cdr (assoc 'sources json-input))
                               :language (cdr (assoc 'language json-input))
                               :path-filters path-filters
                               :search-mode (and (stringp raw-search-mode) raw-search-mode)
                               :match-mode match-mode
                               :any-max-candidates any-max-candidates
                               :max-snippet-tokens (cdr (assoc 'max_snippet_tokens json-input))
                               :include-metadata (not (eq (cdr (assoc 'include_metadata json-input))
                                                          :json-false))))
                 (result (lisply-search params))
                 (json-result (lisply-search--plist-to-alist result)))
            (emacs-lisply-send-response json-result))
        (error
         (emacs-lisply-send-response
          `(("error" . ,(format "%s" err)))))))))

(when (featurep 'simple-httpd)
  (defservlet* lisply/lisply-search application/json ()
    "Handle the lisply_search endpoint."
    (lisply-search--serve-http-query
     (and (fboundp 'emacs-lisply-parse-json-body)
          (emacs-lisply-parse-json-body)))))

(provide 'lisply-search)
;;; lisply-search.el ends here
