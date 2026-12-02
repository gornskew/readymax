;;; skewed-stream-test.el --- tests for skewed-stream.el  -*- lexical-binding: t; -*-

;; Copyright © 2026 Gornskew Enterprises
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.  Distributed WITHOUT
;; ANY WARRANTY; see <https://www.gnu.org/licenses/agpl-3.0.html>.

;;; Commentary:

;; Run from this directory, in an Emacs of its own:
;;
;;     emacs -Q --batch -L . -l skewed-stream-test.el \
;;           -f ert-run-tests-batch-and-exit
;;
;; A batch Emacs has one frame and no redisplay, so the frame plays the
;; stream frame and the guard is called directly where redisplay would
;; call it.  What a real terminal shows is checked by hand.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'skewed-stream)

(defvar skewed-stream-test--root nil
  "A scratch tree: allowed/ (with a link to private/), private/, other.txt.")

(defmacro skewed-stream-test--with-tree (&rest body)
  "Run BODY with a scratch tree, allowed/ allowed, and the frame streaming."
  (declare (indent 0))
  `(let* ((skewed-stream-test--root
           (file-name-as-directory (make-temp-file "skewed-stream-" t)))
          (root skewed-stream-test--root)
          (skewed-stream-allowed-paths (list (concat root "allowed/")))
          (skewed-stream-private-words '("[Ss]ecret-word"))
          (set-message-functions (list #'set-minibuffer-message)))
     (ignore root)
     (make-directory (concat root "allowed/sub") t)
     (make-directory (concat root "private") t)
     (write-region "(defun ok ())\n" nil (concat root "allowed/ok.lisp"))
     (write-region "a secret-word here\n" nil (concat root "allowed/words.lisp"))
     (write-region "private\n" nil (concat root "private/p.txt"))
     (write-region "other\n" nil (concat root "other.txt"))
     (write-region "k\n" nil (concat root "allowed/server.key"))
     (make-symbolic-link (concat root "private") (concat root "allowed/link"))
     (unwind-protect
         (progn ,@body)
       (skewed-stream-frame-off)
       (dolist (name '("*stream*" "*stream: not shown*"))
         (when (get-buffer name) (kill-buffer name)))
       (dolist (b (buffer-list))
         (when (and (buffer-file-name b)
                    (string-prefix-p root (buffer-file-name b)))
           (with-current-buffer b (set-buffer-modified-p nil))
           (kill-buffer b)))
       (delete-directory root t))))

(defun skewed-stream-test--visit (file)
  "A buffer visiting FILE under the scratch root, without hooks."
  (let ((enable-local-variables nil))
    (find-file-noselect (concat skewed-stream-test--root file) t)))

;;;; What is private

(ert-deftest skewed-stream-test-paths ()
  "The allowlist, the private patterns and links."
  (skewed-stream-test--with-tree
    (should-not (skewed-stream-path-private-p (concat root "allowed/ok.lisp")))
    (should-not (skewed-stream-path-private-p (concat root "allowed/sub/")))
    (should (skewed-stream-path-private-p (concat root "other.txt")))
    (should (skewed-stream-path-private-p (concat root "private/p.txt")))
    (should (skewed-stream-path-private-p (concat root "allowed/server.key")))
    ;; A link inside the allowed tree that leads out of it.
    (should (skewed-stream-path-private-p (concat root "allowed/link/p.txt")))
    ;; Without an allowlist only the patterns count.
    (let ((skewed-stream-allowed-paths nil))
      (should-not (skewed-stream-path-private-p (concat root "other.txt")))
      (should (skewed-stream-path-private-p "/home/someone/.ssh/id_ed25519"))
      (should (skewed-stream-path-private-p "/srv/.secrets/token")))))

(ert-deftest skewed-stream-test-listable ()
  "Completion may offer the way to an allowed tree and nothing beside it."
  (skewed-stream-test--with-tree
    (should (skewed-stream--listable-p root))
    (should (skewed-stream--listable-p (concat root "allowed/")))
    (should (skewed-stream--listable-p (concat root "allowed/ok.lisp")))
    (should-not (skewed-stream--listable-p (concat root "private/")))
    (should-not (skewed-stream--listable-p (concat root "other.txt")))))

(ert-deftest skewed-stream-test-text ()
  "Words and file names in running text."
  (skewed-stream-test--with-tree
    (should (skewed-stream-text-private-p "this has a Secret-word in it"))
    (should (skewed-stream-text-private-p
             (format "Saving file %sprivate/p.txt..." root)))
    (should (skewed-stream-text-private-p (format "Wrote %sother.txt" root)))
    (should-not (skewed-stream-text-private-p
                 (format "Saving file %sallowed/ok.lisp..." root)))
    (should-not (skewed-stream-text-private-p "and/or is not a file name"))
    (should-not (skewed-stream-text-private-p "Mark set"))))

(ert-deftest skewed-stream-test-buffers ()
  "Buffers judged by name, file, directory and text."
  (skewed-stream-test--with-tree
    (should-not (skewed-stream-buffer-private-p
                 (skewed-stream-test--visit "allowed/ok.lisp")))
    (should (skewed-stream-buffer-private-p
             (skewed-stream-test--visit "allowed/words.lisp")))
    (should (skewed-stream-buffer-private-p
             (skewed-stream-test--visit "other.txt")))
    (should (skewed-stream-buffer-private-p (get-buffer-create "*Messages*")))
    (let ((dashboard (get-buffer-create "*dashboard*")))
      (unwind-protect (should (skewed-stream-buffer-private-p dashboard))
        (kill-buffer dashboard)))
    ;; Without a file: private unless its name is a known one.
    (let ((draft (get-buffer-create "*a draft for someone*"))
          (help (get-buffer-create "*Help*")))
      (unwind-protect
          (progn
            (should (skewed-stream-buffer-private-p draft))
            (should-not (skewed-stream-buffer-private-p help))
            (let ((skewed-stream-allowed-paths nil))
              (should-not (skewed-stream-buffer-private-p draft))))
        (kill-buffer draft)
        (kill-buffer help)))
    ;; A directory buffer is judged by its directory.
    (let ((listing (dired-noselect (concat root "private/"))))
      (unwind-protect (should (skewed-stream-buffer-private-p listing))
        (kill-buffer listing)))
    (should-not (skewed-stream-buffer-private-p (skewed-stream--buffer)))))

;;;; The frame

(ert-deftest skewed-stream-test-frame-and-guard ()
  "The frame opens on *stream*, and the guard swaps a private buffer."
  (skewed-stream-test--with-tree
    (skewed-stream-frame)
    (should (skewed-stream-frame-p))
    (should (equal (buffer-name (window-buffer)) "*stream*"))
    (with-current-buffer "*stream*"
      (should (equal default-directory (concat root "allowed/"))))
    (should (memq #'skewed-stream-guard-frame
                  (default-value 'window-buffer-change-functions)))
    (set-window-buffer (selected-window)
                       (skewed-stream-test--visit "other.txt"))
    (skewed-stream-guard-frame (selected-frame))
    (should (equal (buffer-name (window-buffer)) "*stream: not shown*"))
    (set-window-buffer (selected-window)
                       (skewed-stream-test--visit "allowed/ok.lisp"))
    (skewed-stream-guard-frame (selected-frame))
    (should (equal (file-name-nondirectory
                    (buffer-file-name (window-buffer)))
                   "ok.lisp"))
    ;; Off: nothing is guarded any more, and the arrangements are down.
    (skewed-stream-frame-off)
    (should-not (skewed-stream-frame-p))
    (should-not (memq #'skewed-stream-guard-frame
                      (default-value 'window-buffer-change-functions)))
    (should-not (advice-member-p #'skewed-stream--file-table
                                 'completion-file-name-table))
    (set-window-buffer (selected-window)
                       (skewed-stream-test--visit "other.txt"))
    (skewed-stream-guard-frame (selected-frame))
    (should (equal (file-name-nondirectory
                    (buffer-file-name (window-buffer)))
                   "other.txt"))))

(ert-deftest skewed-stream-test-file-completion ()
  "File-name completion offers only what may be shown, in a stream frame."
  (skewed-stream-test--with-tree
    (let ((before (all-completions root #'read-file-name-internal)))
      (should (member "private/" before))
      (should (member "other.txt" before))
      (skewed-stream-frame)
      (let ((after (all-completions root #'read-file-name-internal)))
        (should (member "allowed/" after))
        (should-not (member "private/" after))
        (should-not (member "other.txt" after)))
      (let ((inside (all-completions (concat root "allowed/")
                                     #'read-file-name-internal)))
        (should (member "ok.lisp" inside))
        (should (member "sub/" inside))
        (should-not (member "server.key" inside)))
      (should-not (test-completion (concat root "other.txt")
                                   #'read-file-name-internal))
      (skewed-stream-frame-off)
      (should (member "private/"
                      (all-completions root #'read-file-name-internal))))))

(ert-deftest skewed-stream-test-buffer-completion ()
  "Buffer-name completion hides private buffers, in a stream frame."
  (skewed-stream-test--with-tree
    (let ((ok (skewed-stream-test--visit "allowed/ok.lisp"))
          (other (skewed-stream-test--visit "other.txt")))
      (skewed-stream-frame)
      (let ((names (all-completions "" #'internal-complete-buffer)))
        (should (member (buffer-name ok) names))
        (should-not (member (buffer-name other) names)))
      (skewed-stream-frame-off)
      (should (member (buffer-name other)
                      (all-completions "" #'internal-complete-buffer))))))

(ert-deftest skewed-stream-test-messages ()
  "A private message is dropped while a stream frame is selected."
  (skewed-stream-test--with-tree
    (let ((private (format "Wrote %sother.txt" root)))
      (should-not (skewed-stream--message-filter private))
      (skewed-stream-frame)
      (should (eq (car set-message-functions) #'skewed-stream--message-filter))
      (should (eq t (skewed-stream--message-filter private)))
      (should-not (skewed-stream--message-filter "Mark set"))
      (skewed-stream-frame-off)
      (should-not (memq #'skewed-stream--message-filter set-message-functions))
      (should-not (skewed-stream--message-filter private)))))

;;; skewed-stream-test.el ends here
