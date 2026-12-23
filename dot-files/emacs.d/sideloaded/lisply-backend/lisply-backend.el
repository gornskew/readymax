;;; lisply-backend.el --- Let AI agents work in this Emacs, over the Lisply protocol  -*- lexical-binding: t; -*-

;; Copyright © 2026 Gornskew Enterprises

;; Author: David John Cooper <david.cooper@genworks.com>
;; Assisted-by: Claude:claude-opus-5-6
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (simple-httpd "1.8"))
;; Keywords: lisp, tools, comm
;; URL: https://github.com/genworks/lisply-backend
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.  Distributed WITHOUT
;; ANY WARRANTY; see <https://www.gnu.org/licenses/agpl-3.0.html>.

;;; Commentary:

;; Lisply is a small protocol, HTTP carrying JSON, by which a program
;; asks a running Lisp to evaluate code and asks it what else it offers.
;; This package makes a running Emacs answer it.
;;
;; AI agents speak MCP, not Lisply, so a middleware normally stands
;; between the two.  lisply-mcp is the default one and is written in
;; JavaScript; any program that speaks both protocols will do.  The
;; protocol is described at
;; <https://github.com/genworks/lisply-mcp/blob/devo/BACKEND-REQS.md>.
;;
;; To start it, bound to this machine only, after a warning:
;;
;;   M-x lisply-enable-host-server
;;
;; WARNING: whoever can reach the port can run any code in this Emacs,
;; with your privileges.  Read the README's section on safety first.
;;
;; A distribution that carries this package can add to the guides agents
;; are given: see `emacs-lisply-docs' and `emacs-lisply-instructions'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'simple-httpd)
(require 'lisply-http-setup)
(require 'lisply-search)
(require 'lisply-shell-guard)
(require 'lisply-file-tools)
(require 'lisply-edit-helpers)
(require 'lisply-sexp-write)
(require 'lisply-secret)          ; the optional X-Lisply-Secret check

(defconst emacs-lisply-directory
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "The directory this package was loaded from.")

;;;; The guides agents are given

(defvar emacs-lisply-docs
  '(("primer"
     "READ FIRST: the short guide to working through this Emacs -- the file helpers, and the rules that keep the daemon answering"
     "PRIMER.md")
    ("claude-md"
     "The reference behind the primer: evaluating code, reading and editing files, Lisp structure, search"
     "CLAUDE.md"))
  "The documents served under /lisply/docs, each (ID DESCRIPTION FILE...).
A document is its FILEs joined in order, so a distribution can add a
page of its own to one of the package's by listing both.  A relative
FILE is looked up in `emacs-lisply-directory'.  An agent chooses by
DESCRIPTION.  To change the list, set this before or after loading.")

(defvar emacs-lisply-instructions '("INSTRUCTIONS.md")
  "The files joined to make the text served at /lisply/instructions.
The middleware hands it to every agent as it connects, so keep it short:
lisply-mcp passes on the first 4000 characters.  A relative file is
looked up in `emacs-lisply-directory'.")

(defun emacs-lisply--doc-file (file)
  "The full name of the guide FILE."
  (expand-file-name file emacs-lisply-directory))

(defun emacs-lisply--insert-files (files)
  "Insert FILES at point, one after another with a blank line between.
A file that is not there leaves a line that says so."
  (let ((first t))
    (dolist (file (mapcar #'emacs-lisply--doc-file files))
      (unless first (insert "\n"))
      (setq first nil)
      (if (file-readable-p file)
          (goto-char (+ (point) (cadr (insert-file-contents file))))
        (insert "Documentation file not found: " file "\n")))))

;;;; The tools

(defvar emacs-lisply-tools
  (vector
   ;; ping_lisp tool (generic name)
   `(("name" . "ping_lisp")
     ("description" . "Check if the Lisp server is pingable")
     ("inputSchema" . (("type" . "object")
                       ("properties" . ,(make-hash-table))
                       ("required" . []))))

   ;; lisp_eval tool (generic name for consistent with Gendl)
   `(("name" . "lisp_eval")
     ("description" . "Evaluate Emacs Lisp code in this server's long-running Emacs daemon.  Only the first top-level form is evaluated; wrap several in progn.  This is also the preferred way to read, search and edit workspace files: (lisply-read FILE START END), (lisply-grep PATTERN DIR), (lisply-replace FILE OLD NEW) and (lisply-form-replace FILE NAME TEXT) are bounded, balance-checked and safe for the person's open buffers; (lisply-help) lists them all and get_docs(id=\"primer\") is the short guide.")
     ("inputSchema" . (("type" . "object")
                       ("properties" . (("code" . (("type" . "string")
                                                   ("description" . "The Emacs Lisp code to evaluate")))
                                        ("package" . (("type" . "string")
                                                      ("description" . "Not used in Emacs Lisp but kept for protocol compatibility")))))
                       ("required" . ["code"]))))

   ;; lisply_search tool: search over the corpus index and the corpora
   ;; the deployment provides (lisply-search.el); lexical, or by meaning
   ;; where there are embeddings.  Listed only when there is something to
   ;; search (`emacs-lisply--available-tools').
   `(("name" . "lisply_search")
     ("description" . ,(concat "Search the indexed corpus"
                               (and lisply-search-corpus-description
                                    (concat ": " lisply-search-corpus-description))
                               ".  Lexical: by default every query term must appear in one snippet; when nothing holds every term the search retries with any-term matching and says so in `warning'.  Hyphenated tokens such as hidden-objects are matched verbatim and ranked up, as is the snippet that DEFINES a queried name.  Each hit carries the file path, the snippet's line range, and match_line (the first line holding a query term).  search_mode semantic ranks by meaning and hybrid fuses both rankings, where the deployment provides an embedding server and embeddings for the corpus; otherwise the search is lexical, and the response's search_mode says which ranking was used."))
     ("inputSchema" . (("type" . "object")
                       ("properties" . (("query" . (("type" . "string")
                                                    ("description" . "Keyword or natural-language query; stopwords are ignored")))
                                        ("k" . (("type" . "integer")
                                                ("description" . "Max number of hits to return (default 8)")))
                                        ("sources" . (("type" . "array")
                                                      ("items" . (("type" . "string")))
                                                      ("description" . "Logical sources to restrict search; the response's sources field lists what the index carries")))
                                        ("path_filters" . (("type" . "array")
                                                           ("items" . (("type" . "string")))
                                                           ("description" . "Repo-relative path prefixes or globs (* within one directory, ** across), e.g. geom-base/wire/*")))
                                        ("language" . (("type" . "string")
                                                       ("description" . "Language hint, e.g. lisp, gdl, gendl, markdown")))
                                        ("match_mode" . (("type" . "string")
                                                         ("description" . "all (default: every term in one snippet, retried as any when nothing matches) or any")))
                                        ("any_max_candidates" . (("type" . "integer")
                                                                 ("description" . "Cap on the candidates gathered in any mode")))
                                        ("search_mode" . (("type" . "string")
                                                          ("description" . "lexical (default), semantic (by meaning: plain-language questions) or hybrid (both rankings fused); semantic and hybrid fall back to lexical where no embeddings are available")))
                                        ("max_snippet_tokens" . (("type" . "integer")
                                                                 ("description" . "Soft cap for snippet length (default 512); a longer snippet is excerpted from just above its first matching line")))
                                        ("include_metadata" . (("type" . "boolean")
                                                               ("description" . "Include metadata in hits (default true)")))))
                       ("required" . ["query"]))))

   ;; http_request, get_docs and get_docs_list are the middleware's own
   ;; tools, not this backend's.
   )
  "The tool definitions this backend can offer, as a vector.")

(defun emacs-lisply--available-tools ()
  "`emacs-lisply-tools' without lisply_search when nothing is indexed."
  (if (lisply-search-available-p)
      emacs-lisply-tools
    (cl-remove "lisply_search" emacs-lisply-tools
               :key (lambda (tool) (cdr (assoc "name" tool)))
               :test #'equal)))

(defun emacs-lisply-generate-tool-description ()
  "The answer to /lisply/tools/list."
  `(("tools" . ,(emacs-lisply--available-tools))))

;;;; Endpoints

;; The paths are fixed by the `defservlet*' names below; the variables in
;; lisply-http-setup.el that name them are kept for reference.

(defservlet* lisply/ping-lisp text/plain ()
  "Answer pong."
  (emacs-lisply-log "Handling ping-lisp request")
  (insert "pong"))

(defservlet* lisply/resources/list application/json ()
  "Answer with the MCP resources, of which there are none."
  (emacs-lisply-log "Handling tools/resources request")
  (emacs-lisply-send-response nil))

(defservlet* lisply/prompts/list application/json ()
  "Answer with the MCP prompts, of which there are none."
  (emacs-lisply-log "Handling prompts/resources request")
  (emacs-lisply-send-response nil))

(defservlet* lisply/tools/list application/json ()
  "Answer with the tools this backend offers."
  (emacs-lisply-log "Handling tools/list request")
  (emacs-lisply-send-response (emacs-lisply-generate-tool-description)))

(defservlet* lisply/lisp-eval application/json ()
  "Evaluate the Emacs Lisp in the request's `code'."
  (emacs-lisply-log "Handling lisp-eval request")
  (let* ((json-input (emacs-lisply-parse-json-body))
         (code (and json-input (cdr (assoc 'code json-input))))
         (stdout-string "")
         (result nil)
         (error nil)
         (success nil))
    (emacs-lisply-log "Attempting to evaluate code: %s" (or code "nil"))
    (cond
     ((null json-input)
      (setq error "Malformed or missing input. This endpoint needs a JSON object with {code: <elisp-expression>}."))

     ((null code)
      (setq error "Missing required 'code' parameter"))

     ((lisply-payload-lint code)
      ;; The refusal goes back as a success: some relays flatten a failure
      ;; to a bare "Tool execution failed", which would hide the advice.
      (setq result (concat "LISPLY-GUARD REFUSED: " (lisply-payload-lint code)))
      (setq success t))

     (t
      (emacs-lisply-log "About to evaluate apparently valid code..")
      (condition-case err
          (progn
            (setq stdout-string
                  (with-temp-buffer
                    (let ((standard-output (current-buffer)))
                      (setq result (eval (read code)))
                      (buffer-string))))
            (setq success t))
        (error
         (setq error (format "%s" err))))))

    (emacs-lisply-log "About to send response with result.. %S" (or result "nil"))
    (emacs-lisply-send-response
     `(("success" . ,success)
       ("result" . ,(format "%s" (or result "")))
       ("stdout" . ,stdout-string)
       ,@(when error `(("error" . ,error)))))))

(defservlet* lisply/specs application/json ()
  "Answer with where this backend is, for a middleware's configuration."
  (emacs-lisply-log "Handling specs request")
  (let ((local-endpoint (format "http://127.0.0.1:%d/lisply" emacs-lisply-port)))
    (insert (format "
{
  \"tools\": {
    \"emacs\": {
      \"url\": \"%s\"
    }
  }
}
" local-endpoint))))

(defservlet* lisply/instructions text/markdown ()
  "Answer with the text every agent is given as it connects."
  (emacs-lisply-log "Handling instructions request")
  (emacs-lisply--insert-files emacs-lisply-instructions))

(defservlet* lisply/docs/list application/json ()
  "Answer with the id, description and path of each of `emacs-lisply-docs'."
  (emacs-lisply-log "Handling docs/list request")
  (emacs-lisply-send-response
   `(("docs" . ,(vconcat
                 (mapcar (lambda (doc)
                           `(("id" . ,(nth 0 doc))
                             ("description" . ,(nth 1 doc))
                             ("path" . ,(emacs-lisply--doc-file (nth 2 doc)))))
                         emacs-lisply-docs))))))

(defservlet* lisply/docs/:id text/markdown ()
  "Answer with the document of `emacs-lisply-docs' whose id is ID."
  (emacs-lisply-log "Handling docs request for %s" id)
  (let ((doc (assoc id emacs-lisply-docs)))
    (if doc
        (emacs-lisply--insert-files (nthcdr 2 doc))
      (insert (format "There is no document %S here.  The documents are: %s.\n"
                      id (mapconcat #'car emacs-lisply-docs ", ")))
      (httpd-send-header t "text/plain" 404))))

;;;; Starting it on your own machine

(defgroup lisply-host nil
  "Running the Lisply backend in the Emacs on your own machine."
  :group 'emacs-lisply)

(defcustom lisply-host-server-risk-acknowledged nil
  "Non-nil means the arbitrary-code-execution risk has been acknowledged.
When nil, `lisply-enable-host-server' asks for confirmation first."
  :type 'boolean :group 'lisply-host)

(defcustom lisply-host-server-bind-address "127.0.0.1"
  "Address `lisply-enable-host-server' binds to.
Loopback by default so it is not reachable from other machines.  Change
only if you understand that a routable address exposes arbitrary code
execution to your network."
  :type 'string :group 'lisply-host)

(defconst lisply--risk-warning
  "============================ SECURITY WARNING ============================
Starting the Lisply server on this HOST Emacs opens an HTTP endpoint that
evaluates arbitrary Emacs Lisp sent by any MCP client that can reach it.
Because Emacs Lisp can read/write your files, run shell commands, and drive
your desktop, this effectively grants an LLM FULL ACCESS TO THIS MACHINE with
your user privileges -- comparable to letting an autonomous agent operate your
computer directly.

An Emacs in a container limits this to what the container can reach; this
one is not in a container.  Only proceed on a machine/account where that
trade-off is acceptable, and keep the bind address on loopback (127.0.0.1)
unless you have a specific reason not to.
========================================================================="
  "Text shown before starting the host Lisply server.")

(defun lisply--connection-hint ()
  "How to point an MCP client at the host server, for the echo area."
  (format (concat "Lisply host server listening on %s:%d.  Point an MCP client at it, e.g.:\n"
                  "  node /path/to/lisply-mcp/scripts/mcp-wrapper.js \\\n"
                  "    --server-name emacs-host \\\n"
                  "    --backend-host %s --http-host-port %d")
          lisply-host-server-bind-address emacs-lisply-port
          lisply-host-server-bind-address emacs-lisply-port))

;;;###autoload
(defun lisply-enable-host-server (&optional no-confirm)
  "Start the Lisply server in the Emacs on this machine, after a warning.
Interactively, prompt with `lisply--risk-warning' unless the risk has
already been acknowledged via `lisply-host-server-risk-acknowledged'.
With optional NO-CONFIRM non-nil (used by unattended startup once the
risk is acknowledged), skip the prompt.  Binds to
`lisply-host-server-bind-address'."
  (interactive)
  (unless (or no-confirm lisply-host-server-risk-acknowledged)
    (unless (yes-or-no-p
             (concat lisply--risk-warning "\n\nStart the Lisply host server anyway? "))
      (user-error "Lisply host server not started"))
    (setq lisply-host-server-risk-acknowledged t)
    (when (and (called-interactively-p 'interactive)
               (y-or-n-p "Remember this acknowledgment across sessions? "))
      (customize-save-variable 'lisply-host-server-risk-acknowledged t)))
  (setq httpd-host lisply-host-server-bind-address)
  (emacs-lisply-start-server)
  (message "%s" (lisply--connection-hint)))

(provide 'lisply-backend)
;;; lisply-backend.el ends here
