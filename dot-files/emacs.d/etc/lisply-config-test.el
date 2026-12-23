;;; lisply-config-test.el --- Tests for what this distribution adds to lisply-backend -*- lexical-binding: t; -*-

;; Copyright © 2026 Gornskew Enterprises
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.  Distributed WITHOUT
;; ANY WARRANTY; see <https://www.gnu.org/licenses/agpl-3.0.html>.

;; The package's own tests are in its repository.  Run these in batch, with
;; simple-httpd on the load path:
;;   emacs --batch -L <simple-httpd> -l lisply-config-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(load (expand-file-name "lisply-config" (file-name-directory (or load-file-name buffer-file-name))))
(lisply--load-backend)

(defun lisply-config-test--text (files)
  "FILES joined as the backend serves them."
  (with-temp-buffer (emacs-lisply--insert-files files) (buffer-string)))

(ert-deftest lisply-config-loads-the-carried-copy ()
  (should (file-equal-p emacs-lisply-directory lisply--backend-directory))
  (should (file-readable-p (expand-file-name "../lisply-backend.version" lisply--backend-directory))))

(ert-deftest lisply-config-every-guide-is-there ()
  (should (equal (mapcar #'car emacs-lisply-docs) '("primer" "claude-md" "main-claude-md")))
  (dolist (file (append emacs-lisply-instructions (mapcan (lambda (d) (copy-sequence (cddr d)))
                                                          emacs-lisply-docs)))
    (should (file-readable-p (emacs-lisply--doc-file file)))))

(ert-deftest lisply-config-instructions-fit ()
  "lisply-mcp passes on the first 4000 characters."
  (should (< (length (lisply-config-test--text emacs-lisply-instructions)) 4000)))

(ert-deftest lisply-config-guides-name-only-helpers-that-exist ()
  (dolist (doc emacs-lisply-docs)
    (with-temp-buffer
      (insert (lisply-config-test--text (cddr doc)))
      (goto-char (point-min))
      (while (re-search-forward "(\\(lisply-[a-z-]+\\)[ )]" nil t)
        (unless (equal (match-string 1) "lisply-mcp") ; prose, not a call
          (should (fboundp (intern (match-string 1)))))))))

(ert-deftest lisply-config-shipped-search-config-is-distributable ()
  "The shipped config bakes only public sources, and only two: this
console's own corpus and a Gendl fallback.  Every other project's
corpus travels with that project (lisply-mcp CORPUS.md), so nothing here
clones a private repository."
  (let* ((config (lisply-search--read-config))
         (sources (lisply-search--config-sources config))
         (names (mapcar (lambda (s) (plist-get s :name)) sources))
         (excludes (lisply-search--config-exclude-paths config)))
    (should (cl-every (lambda (s) (eq (plist-get s :distribution) :public)) sources))
    (should (= (length sources) 2))
    (should (memq :gendl names))
    (should (cl-some (lambda (n) (memq n '(:readymax :readymacs))) names))
    (should (cl-every (lambda (s) (string-prefix-p "/projects/" (plist-get s :root))) sources))
    (should (cl-every (lambda (s) (string-match-p "\\`https://\\(gitlab\\.common-lisp\\.net\\|github\\.com\\)/"
                                                  (plist-get s :repo-url)))
                      sources))
    (dolist (pattern '("**/*.min.css" "**/*.min.js" "**/3rdpty/**"))
      (should (member pattern excludes)))))

(provide 'lisply-config-test)
;;; lisply-config-test.el ends here
