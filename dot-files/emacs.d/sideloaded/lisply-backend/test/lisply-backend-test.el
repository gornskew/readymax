;;; lisply-backend-test.el --- Tests for the Lisply endpoints, over HTTP  -*- lexical-binding: t; -*-

;; Copyright © 2026 Gornskew Enterprises
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.  Distributed WITHOUT
;; ANY WARRANTY; see <https://www.gnu.org/licenses/agpl-3.0.html>.

;; Run in batch only: it starts servers on spare ports.  See tools/test.

(require 'ert)
(require 'url)
(require 'lisply-backend)

(defun lisply-backend-test--ask (path &optional body)
  "Ask the running server for PATH, posting BODY as JSON when given.
Return (STATUS TYPE TEXT)."
  (let* ((url-show-status nil)
         (url-request-method (if body "POST" "GET"))
         (url-request-extra-headers '(("Content-Type" . "application/json")))
         (url-request-data (and body (encode-coding-string (json-encode body) 'utf-8)))
         (buffer (url-retrieve-synchronously
                  (format "http://127.0.0.1:%d/lisply/%s" httpd-port path) t t 10)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (let ((type (save-excursion
                    (and (re-search-forward "^Content-Type: \\([^\r\n]*\\)" nil t)
                         (match-string 1)))))
        (re-search-forward "\r?\n\r?\n")
        (prog1 (list url-http-response-status type
                     (decode-coding-string
                      (buffer-substring-no-properties (point) (point-max)) 'utf-8))
          (kill-buffer buffer))))))

(defun lisply-backend-test--json (path &optional body)
  "The JSON answer to PATH, posting BODY when given."
  (json-parse-string (nth 2 (lisply-backend-test--ask path body)) :object-type 'alist))

(defmacro lisply-backend-test--serving (&rest body)
  "Run BODY with the server up on a spare port, and nothing indexed."
  `(let ((httpd-host "127.0.0.1")
         (emacs-lisply-port 17992)
         (httpd-port 17992)
         (inhibit-message t)
         (emacs-lisply-secret nil)
         (lisply-search-index-path "/nonexistent/index.sexp")
         (lisply-search-corpora-directory "/nonexistent"))
     (unwind-protect (progn (emacs-lisply-start-server) ,@body)
       (emacs-lisply-stop-server))))

(defun lisply-backend-test--file (name)
  "The text of the package's file NAME."
  (with-temp-buffer
    (insert-file-contents (expand-file-name name emacs-lisply-directory))
    (buffer-string)))

(ert-deftest lisply-backend-ping ()
  (lisply-backend-test--serving
   (should (equal (nth 2 (lisply-backend-test--ask "ping-lisp")) "pong"))))

(ert-deftest lisply-backend-eval ()
  (lisply-backend-test--serving
   (let ((answer (lisply-backend-test--json
                  "lisp-eval" '((code . "(progn (princ \"é\") (+ 1 2 3))")))))
     (should (eq (alist-get 'success answer) t))
     (should (equal (alist-get 'result answer) "6"))
     (should (equal (alist-get 'stdout answer) "é")))
   (let ((answer (lisply-backend-test--json "lisp-eval" '((code . "(error \"no luck\")")))))
     (should-not (eq (alist-get 'success answer) t))
     (should (string-match-p "no luck" (alist-get 'error answer))))
   (should (string-match-p "code" (alist-get 'error (lisply-backend-test--json
                                                     "lisp-eval" '((other . 1))))))
   ;; a child process with no time limit is refused, and says why
   (should (string-match-p "LISPLY-GUARD REFUSED"
                           (alist-get 'result (lisply-backend-test--json
                                               "lisp-eval" '((code . "(shell-command \"true\")"))))))))

(ert-deftest lisply-backend-tools-list-names-search-only-when-indexed ()
  (cl-flet ((names () (mapcar (lambda (tool) (alist-get 'name tool))
                              (alist-get 'tools (lisply-backend-test--json "tools/list")))))
    (lisply-backend-test--serving
     (should (equal (names) '("ping_lisp" "lisp_eval")))
     (let ((lisply-search-index-path (make-temp-file "lisply-index-")))
       (unwind-protect
           (should (equal (names) '("ping_lisp" "lisp_eval" "lisply_search")))
         (delete-file lisply-search-index-path))))))

(ert-deftest lisply-backend-serves-its-guides ()
  "Every listed document is there, and is the file it says it is."
  (lisply-backend-test--serving
   (let ((docs (alist-get 'docs (lisply-backend-test--json "docs/list"))))
     (should (equal (mapcar (lambda (d) (alist-get 'id d)) docs) '("primer" "claude-md")))
     (mapc (lambda (d) (should (file-readable-p (alist-get 'path d)))) docs))
   (dolist (spec '(("docs/primer" . "PRIMER.md") ("docs/claude-md" . "CLAUDE.md")
                   ("instructions" . "INSTRUCTIONS.md")))
     (let ((answer (lisply-backend-test--ask (car spec))))
       (should (eql (nth 0 answer) 200))
       (should (string-prefix-p "text/markdown" (nth 1 answer)))
       (should (equal (nth 2 answer) (lisply-backend-test--file (cdr spec))))))))

(ert-deftest lisply-backend-guides-can-be-added-to ()
  "A distribution's own page follows the package's, in the order given."
  (let ((page (make-temp-file "lisply-page-" nil ".md" "## Here\n\nkṛṣṇa\n")))
    (unwind-protect
        (lisply-backend-test--serving
         (let ((emacs-lisply-docs `(("primer" "Read first" "PRIMER.md" ,page)
                                    ("mine" "Another" ,page)))
               (emacs-lisply-instructions (list page "INSTRUCTIONS.md")))
           (should (equal (nth 2 (lisply-backend-test--ask "docs/primer"))
                          (concat (lisply-backend-test--file "PRIMER.md") "\n## Here\n\nkṛṣṇa\n")))
           (should (equal (nth 2 (lisply-backend-test--ask "docs/mine")) "## Here\n\nkṛṣṇa\n"))
           (should (string-prefix-p "## Here" (nth 2 (lisply-backend-test--ask "instructions"))))))
      (delete-file page))))

(ert-deftest lisply-backend-unknown-guide-is-a-404-that-names-the-others ()
  (lisply-backend-test--serving
   (dolist (path '("docs/nonesuch" "docs"))
     (let ((answer (lisply-backend-test--ask path)))
       (should (eql (nth 0 answer) 404))
       (should (string-match-p "primer, claude-md" (nth 2 answer)))))))

(ert-deftest lisply-backend-secret-guards-the-guides ()
  (lisply-backend-test--serving
   (let ((emacs-lisply-secret "s3cret"))
     (dolist (path '("docs/primer" "docs/list" "instructions" "tools/list"))
       (should (eql (nth 0 (lisply-backend-test--ask path)) 403)))
     (should (eql (nth 0 (lisply-backend-test--ask "ping-lisp")) 200)))))

(ert-deftest lisply-backend-instructions-fit ()
  "lisply-mcp passes on the first 4000 characters."
  (should (< (length (lisply-backend-test--file "INSTRUCTIONS.md")) 4000)))

(ert-deftest lisply-backend-guides-name-only-helpers-that-exist ()
  "Every (lisply-NAME ...) in the guides is a function."
  (dolist (name '("PRIMER.md" "CLAUDE.md" "INSTRUCTIONS.md"))
    (with-temp-buffer
      (insert (lisply-backend-test--file name))
      (goto-char (point-min))
      (while (re-search-forward "(\\(lisply-[a-z-]+\\)" nil t)
        (unless (equal (match-string 1) "lisply-mcp") ; prose, not a call
          (should (fboundp (intern (match-string 1)))))))))

(ert-deftest lisply-backend-host-server-asks-first ()
  "Nothing listens when the warning is declined."
  (let ((lisply-host-server-risk-acknowledged nil) started)
    (cl-letf (((symbol-function 'yes-or-no-p) #'ignore)
              ((symbol-function 'emacs-lisply-start-server) (lambda () (setq started t))))
      (should-error (lisply-enable-host-server) :type 'user-error)
      (should-not started))))

(provide 'lisply-backend-test)
;;; lisply-backend-test.el ends here
