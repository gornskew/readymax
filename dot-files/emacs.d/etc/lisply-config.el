;;; lisply-config.el --- Settings and start-up for the Lisply backend -*- lexical-binding: t; -*-

;; Copyright © 2026 Gornskew Enterprises
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.  Distributed WITHOUT
;; ANY WARRANTY; see <https://www.gnu.org/licenses/agpl-3.0.html>.

;;; Commentary:

;; The Lisply backend is a package of its own
;; (https://github.com/genworks/lisply-backend), of which
;; sideloaded/lisply-backend/ is an exact copy: never edit it there.
;; This file and the directory lisply/ beside it hold everything that is
;; particular to this distribution:
;;
;;   lisply/INSTRUCTIONS.md, PRIMER.md, REFERENCE.md
;;       pages added to the end of the package's own guides
;;   lisply/lisply-search-config.sexp
;;       what the image's search index is built from (docker/Dockerfile)

;;; Code:

(defconst lisply--config-directory
  (file-name-directory
   (file-truename (or load-file-name buffer-file-name default-directory)))
  "The directory of this file.")

(defconst lisply--backend-directory
  (expand-file-name "../sideloaded/lisply-backend/" lisply--config-directory)
  "The carried copy of the lisply-backend package.")

(add-to-list 'load-path lisply--backend-directory)

;; The guides: the package's, each with this distribution's page after it,
;; and the repository's own CLAUDE.md.
(let ((here (expand-file-name "lisply/" lisply--config-directory)))
  (setq emacs-lisply-instructions
        (list "INSTRUCTIONS.md" (expand-file-name "INSTRUCTIONS.md" here))

        emacs-lisply-docs
        `(("primer"
           "READ FIRST: the short guide to working through this Emacs -- the file helpers, and the rules that keep the daemon answering"
           "PRIMER.md" ,(expand-file-name "PRIMER.md" here))
          ("claude-md"
           "The reference behind the primer: evaluating code, reading and editing files, Lisp structure, search"
           "CLAUDE.md" ,(expand-file-name "REFERENCE.md" here))
          ("main-claude-md"
           "The guide to this distribution: what runs beside this Emacs, how things are done here, and working on its repository"
           ,(expand-file-name "../../../CLAUDE.md" lisply--config-directory)))

        lisply-search-services-path (expand-file-name "lisply-search-config.sexp" here)
        lisply-search-index-path (expand-file-name "lisply-search-index.sexp" here)
        lisply-search-source-directory "/projects"
        lisply-search-corpus-description
        "Gendl/GDL source and docs, the console's own configuration, and the Genworks training material"

        lisply-gendl-default-room "bridge"
        lisply-gendl-secret-file "/projects/.secrets/lisply-secret"
        lisply-gendl-rooms-function
        (lambda ()
          (and (fboundp 'skewed-get-lisply-backends) (skewed-get-lisply-backends)))))

(autoload 'lisply-enable-host-server "lisply-backend"
  "Start the Lisply server in the Emacs on this machine, after a warning." t)

(defcustom lisply-host-server-enable nil
  "If non-nil, auto-start the Lisply MCP server in a *host* (non-container) Emacs.
Off by default.  Enabling this lets any MCP client that can reach the server
evaluate arbitrary Emacs Lisp in this Emacs -- i.e. run arbitrary code on this
machine with your privileges.  Prefer `M-x lisply-enable-host-server' for a
one-off; set this (e.g. via \"./setup --with-mcp\", which also sets
`lisply-host-server-risk-acknowledged' after its own confirmation, so that a
daemon does not start on a prompt) for automatic startup."
  :type 'boolean :group 'lisply-host)

(defun lisply--load-backend ()
  "Ensure `simple-httpd' is available and load the lisply-backend package."
  (unless (require 'simple-httpd nil t)
    ;; In a sealed container image this package is baked in; if it is
    ;; missing that is an image-build bug and fetching it at runtime
    ;; would violate the airgap guarantee -- fail loudly instead.
    (when (bound-and-true-p skewed-emacs-sealed?)
      (error "simple-httpd missing from sealed image -- image-build bug; refusing to fetch at runtime"))
    (when (and (fboundp 'package-installed-p)
               (not (package-installed-p 'simple-httpd)))
      (package-refresh-contents)
      (package-install 'simple-httpd))
    (require 'simple-httpd))
  (require 'lisply-backend))

(defun lisply-maybe-autostart ()
  "Start the Lisply server appropriately for the current environment.
Container: start on 0.0.0.0 honoring START_HTTP (unchanged behavior).
Host: start only when `lisply-host-server-enable' is set, gated on the
acknowledgment, bound to loopback.  Does nothing during a Docker build."
  (cond
   ((bound-and-true-p skewed-emacs-docker-build?) nil)
   ((getenv "SKEWED_EMACS_CONTAINER")
    (unless (string= (getenv "START_HTTP") "false")
      (lisply--load-backend)
      (setq httpd-host "0.0.0.0")
      (emacs-lisply-start-server)
      (message "Lisply server started on 0.0.0.0:%d (container)" emacs-lisply-port)))
   (lisply-host-server-enable
    (lisply--load-backend)
    (cond
     (lisply-host-server-risk-acknowledged
      (lisply-enable-host-server t))
     (noninteractive
      (message (concat "lisply-host-server-enable is set but the risk is not "
                       "acknowledged; not starting.  Run M-x lisply-enable-host-server "
                       "or set lisply-host-server-risk-acknowledged.")))
     (t (lisply-enable-host-server))))))

(provide 'lisply-config)
;;; lisply-config.el ends here
