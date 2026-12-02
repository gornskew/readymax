;;; skewed-stream.el --- keep private buffers out of a frame being streamed  -*- lexical-binding: t; -*-

;; Copyright © 2026 Gornskew Enterprises
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.  Distributed WITHOUT
;; ANY WARRANTY; see <https://www.gnu.org/licenses/agpl-3.0.html>.

;;; Commentary:

;; A stream frame is a frame whose picture goes out live: a screen
;; capture of the terminal it runs in, sent to a streaming service.
;; Off unless asked for.  A frame becomes one with
;;
;;     emacsclient -t -e '(skewed-stream-frame)'
;;
;; or `M-x skewed-stream-frame', and stops being one with
;; `M-x skewed-stream-frame-off' or by being deleted.  Other frames of
;; the same daemon are untouched.
;;
;; In a stream frame:
;;
;;   - a window that comes to show a private buffer shows a neutral
;;     placeholder instead, before the frame is redrawn;
;;   - file-name and buffer-name completion offer only what may be
;;     shown, so a directory listing never names a private file;
;;   - while a stream frame is selected, an echo-area message that
;;     names a private path or word is not displayed.
;;
;; WHAT IS PRIVATE.  A buffer is private when
;;
;;   - its name matches `skewed-stream-private-buffer-names';
;;   - its file is private (for a Dired, Magit, compilation or grep
;;     buffer, its directory): the name matches
;;     `skewed-stream-private-paths', or `skewed-stream-allowed-paths' is
;;     non-nil and the file lies under none of those directories.  The
;;     name and the true name (links followed) are both checked;
;;   - its text matches `skewed-stream-private-words'.
;;
;; With `skewed-stream-allowed-paths' set the guard fails closed:
;; everything outside the named trees is private, and so is a buffer
;; with no file unless its name matches
;; `skewed-stream-allowed-buffer-names' (help, completions, a REPL...).
;; That is the setting to use.  The settings are ordinary variables, so a caller sets them
;; in the same `-e' form, or in ~/.emacs-local.
;;
;; NOT HERE.  Typing is not checked: a word typed into an allowed buffer
;; stays on screen, as does whatever is typed into the minibuffer.  A
;; buffer is checked when a window comes to show it, not as its text
;; grows (a compilation log that later prints a private path stays up).
;; Programs other than Emacs on the same screen are the capture's
;; business.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defgroup skewed-stream nil
  "Keep private buffers out of a frame being streamed."
  :group 'frames)

(defcustom skewed-stream-allowed-paths nil
  "Directories whose files may be shown in a stream frame.
When non-nil, every file outside them is private.  Absolute names."
  :type '(repeat directory))

(defcustom skewed-stream-private-paths
  '("/\\.secrets\\(?:/\\|\\'\\)"
    "/\\.ssh\\(?:/\\|\\'\\)"
    "/\\.gnupg\\(?:/\\|\\'\\)"
    "/\\.password-store\\(?:/\\|\\'\\)"
    "/\\.authinfo"
    "/\\.netrc\\'"
    "/\\.env\\(?:\\.[^/]*\\)?\\'"
    "\\.pem\\'"
    "\\.key\\'")
  "Regexps matched against absolute file names that are never shown."
  :type '(repeat regexp))

(defcustom skewed-stream-private-buffer-names
  '("\\`\\*dashboard\\*"
    "\\`\\*Org Agenda"
    "\\`\\*Messages\\*"
    "\\`\\*Backtrace\\*"
    "\\`\\*vterm"
    "\\`\\*eat"
    "\\`\\*shell"
    "\\`\\*eshell"
    "\\`\\*terminal"
    "\\`\\*ansi-term"
    "\\`\\*lisply"
    "\\`\\*claude")
  "Regexps matched against buffer names that are never shown."
  :type '(repeat regexp))

(defcustom skewed-stream-allowed-buffer-names
  '("\\`\\*scratch\\*\\'"
    "\\`\\*Completions\\*\\'"
    "\\`\\*Help\\*\\'"
    "\\`\\*Apropos\\*\\'"
    "\\`\\*info\\*"
    "\\`\\*xref\\*\\'"
    "\\`\\*Occur\\*\\'"
    "\\`\\*slime-repl "
    "\\`\\*sldb "
    "\\`\\*slime-description\\*\\'"
    "\\`\\*slime-compilation\\*\\'"
    "\\`\\*slime-macroexpansion\\*\\'"
    "\\`\\*inspector "
    "\\`\\*ielm\\*\\'")
  "Regexps for buffers without a file that may be shown.
Consulted only when `skewed-stream-allowed-paths' is non-nil: then a
buffer that visits no file, and is not a directory buffer, is private
unless its name matches one of these.  So a buffer some program raises
in the frame -- a draft, a report -- stays off the stream."
  :type '(repeat regexp))

(defcustom skewed-stream-private-words nil
  "Regexps for text that is never shown.
A buffer whose text matches one is private, and so is an echo-area
message."
  :type '(repeat regexp))

(defcustom skewed-stream-greeting ";; This frame is being streamed.\n\n"
  "Text the `*stream*' buffer starts with."
  :type 'string)

(defconst skewed-stream-buffer-name "*stream*"
  "The neutral buffer a stream frame opens on.")

(defconst skewed-stream-placeholder-name "*stream: not shown*"
  "The buffer shown in place of a private one.")

(defconst skewed-stream--directory-modes
  '(dired-mode magit-mode compilation-mode grep-mode vc-dir-mode)
  "Modes whose buffers are judged by their `default-directory'.")

;;;; Frames

(defun skewed-stream-frame-p (&optional frame)
  "Non-nil when FRAME (default: the selected frame) is a stream frame."
  (and (frame-live-p (or frame (selected-frame)))
       (frame-parameter frame 'skewed-stream)))

(defun skewed-stream--frames ()
  "The live stream frames."
  (cl-remove-if-not #'skewed-stream-frame-p (frame-list)))

(defun skewed-stream--active-p ()
  "Non-nil when input or output now belongs to a stream frame."
  (or (skewed-stream-frame-p)
      (let ((w (minibuffer-selected-window)))
        (and w (skewed-stream-frame-p (window-frame w))))))

;;;; What is private

(defun skewed-stream--directory (name)
  "NAME as an absolute directory name."
  (file-name-as-directory (expand-file-name name)))

(defun skewed-stream--under-p (file dir)
  "Non-nil when FILE is DIR or lies under it."
  (string-prefix-p (skewed-stream--directory dir)
                   (file-name-as-directory file)))

(defun skewed-stream--matches-p (regexps string)
  "Non-nil when one of REGEXPS matches STRING."
  (cl-some (lambda (re) (string-match-p re string)) regexps))

(defun skewed-stream--name-private-p (name)
  "Non-nil when the absolute file NAME may not be shown."
  (or (skewed-stream--matches-p skewed-stream-private-paths name)
      (and skewed-stream-allowed-paths
           (not (cl-some (lambda (dir) (skewed-stream--under-p name dir))
                         skewed-stream-allowed-paths)))))

(defun skewed-stream-path-private-p (file)
  "Non-nil when FILE may not be shown in a stream frame."
  (let ((name (expand-file-name file)))
    (or (skewed-stream--name-private-p name)
        (let ((true (ignore-errors (file-truename name))))
          (and true
               (not (equal (directory-file-name true)
                           (directory-file-name name)))
               (skewed-stream--name-private-p true))))))

(defun skewed-stream--leads-to-allowed-p (file)
  "Non-nil when FILE is a directory above an allowed one."
  (let ((dir (skewed-stream--directory file)))
    (cl-some (lambda (allowed)
               (string-prefix-p dir (skewed-stream--directory allowed)))
             skewed-stream-allowed-paths)))

(defun skewed-stream--listable-p (file)
  "Non-nil when FILE may be offered by completion in a stream frame.
A directory that only leads to an allowed one is offered, so the way
there can be typed, but nothing beside it is."
  (or (not (skewed-stream-path-private-p file))
      (and skewed-stream-allowed-paths
           (not (skewed-stream--matches-p skewed-stream-private-paths
                                          (expand-file-name file)))
           (skewed-stream--leads-to-allowed-p file))))

(defconst skewed-stream--path-regexp
  "\\(?:\\`\\|[ \t\n\"'`(<=:]\\)\\(\\(?:~\\|/\\)[^ \t\n\"'`()<>]*\\)"
  "A file name in running text: group 1, after a start or a separator.")

(defun skewed-stream-text-private-p (text)
  "Non-nil when TEXT holds a private word or names a private file."
  (or (skewed-stream--matches-p skewed-stream-private-words text)
      (let ((start 0) found)
        (while (and (not found)
                    (string-match skewed-stream--path-regexp text start))
          (let ((name (match-string 1 text)))
            (setq start (max (match-end 0) (1+ start)))
            (when (and (> (length name) 1)
                       (or (string-prefix-p "/" name)
                           (string-prefix-p "~/" name))
                       (skewed-stream-path-private-p name))
              (setq found t))))
        found)))

(defun skewed-stream--own-buffer-p (buffer)
  "Non-nil when BUFFER is one this file makes."
  (member (buffer-name buffer)
          (list skewed-stream-buffer-name skewed-stream-placeholder-name)))

(defun skewed-stream-buffer-private-p (buffer)
  "Non-nil when BUFFER may not be shown in a stream frame."
  (and (buffer-live-p buffer)
       (not (skewed-stream--own-buffer-p buffer))
       (not (minibufferp buffer))
       (with-current-buffer buffer
         (or (skewed-stream--matches-p skewed-stream-private-buffer-names
                                       (buffer-name))
             (let ((file (or buffer-file-name
                             (and (cl-some #'derived-mode-p
                                           skewed-stream--directory-modes)
                                  default-directory))))
               (if file
                   (skewed-stream-path-private-p file)
                 (and skewed-stream-allowed-paths
                      (not (skewed-stream--matches-p
                            skewed-stream-allowed-buffer-names
                            (buffer-name))))))
             (and skewed-stream-private-words
                  (save-excursion
                    (save-restriction
                      (widen)
                      (cl-some (lambda (re)
                                 (goto-char (point-min))
                                 (re-search-forward re nil t))
                               skewed-stream-private-words))))))))

;;;; The guard

(defun skewed-stream--placeholder ()
  "The buffer shown in place of a private one."
  (or (get-buffer skewed-stream-placeholder-name)
      (with-current-buffer (get-buffer-create skewed-stream-placeholder-name)
        (insert "\n  This buffer is not shown on the stream.\n")
        (setq buffer-read-only t)
        (current-buffer))))

(defun skewed-stream-guard-frame (frame)
  "Show the placeholder in each window of FRAME that shows a private buffer.
Does nothing unless FRAME is a stream frame."
  (when (skewed-stream-frame-p frame)
    (save-match-data
      (dolist (window (window-list frame 'never))
        (when (skewed-stream-buffer-private-p (window-buffer window))
          (set-window-buffer window (skewed-stream--placeholder)))))))

(defun skewed-stream--file-table (table string pred action)
  "Around `completion-file-name-table': hide private files in a stream frame.
TABLE is the original; STRING, PRED and ACTION are its arguments."
  (if (not (skewed-stream--active-p))
      (funcall table string pred action)
    (funcall table string
             (lambda (name)
               (and (skewed-stream--listable-p (expand-file-name name))
                    (or (null pred) (funcall pred name))))
             action)))

(defun skewed-stream--buffer-table (table string pred action)
  "Around `internal-complete-buffer': hide private buffers in a stream frame.
TABLE is the original; STRING, PRED and ACTION are its arguments."
  (if (not (skewed-stream--active-p))
      (funcall table string pred action)
    (funcall table string
             (lambda (entry)
               (let ((buffer (get-buffer (if (consp entry) (car entry) entry))))
                 (and buffer
                      (not (skewed-stream-buffer-private-p buffer))
                      (or (null pred) (funcall pred entry)))))
             action)))

(defun skewed-stream--message-filter (message)
  "For `set-message-functions': drop MESSAGE when it is private.
Returns t (drop it) only while a stream frame is selected; otherwise
nil, which passes the message on unchanged."
  (and (stringp message)
       (skewed-stream--active-p)
       (save-match-data (skewed-stream-text-private-p message))
       t))

(defun skewed-stream--frame-gone (frame)
  "For `delete-frame-functions': forget FRAME, then take down what is unused."
  (when (frame-parameter frame 'skewed-stream)
    (set-frame-parameter frame 'skewed-stream nil)
    (skewed-stream--sync)))

(defun skewed-stream--sync ()
  "Put the shared arrangements up while a stream frame exists, down when none does."
  (if (skewed-stream--frames)
      (progn
        (add-hook 'window-buffer-change-functions #'skewed-stream-guard-frame)
        (add-hook 'delete-frame-functions #'skewed-stream--frame-gone)
        (advice-add 'completion-file-name-table :around
                    #'skewed-stream--file-table)
        (advice-add 'internal-complete-buffer :around
                    #'skewed-stream--buffer-table)
        (unless (memq #'skewed-stream--message-filter set-message-functions)
          (setq set-message-functions
                (cons #'skewed-stream--message-filter set-message-functions))))
    (remove-hook 'window-buffer-change-functions #'skewed-stream-guard-frame)
    (remove-hook 'delete-frame-functions #'skewed-stream--frame-gone)
    (advice-remove 'completion-file-name-table #'skewed-stream--file-table)
    (advice-remove 'internal-complete-buffer #'skewed-stream--buffer-table)
    (setq set-message-functions
          (delq #'skewed-stream--message-filter set-message-functions))))

;;;; Commands

(defun skewed-stream--buffer ()
  "The `*stream*' buffer, made on first use."
  (let ((buffer (get-buffer skewed-stream-buffer-name)))
    (unless buffer
      (setq buffer (get-buffer-create skewed-stream-buffer-name))
      (with-current-buffer buffer
        (lisp-interaction-mode)
        (insert skewed-stream-greeting)))
    (when skewed-stream-allowed-paths
      (with-current-buffer buffer
        (setq default-directory
              (skewed-stream--directory (car skewed-stream-allowed-paths)))))
    buffer))

;;;###autoload
(defun skewed-stream-frame (&optional frame)
  "Make FRAME (default: the selected frame) a stream frame.
It shows the `*stream*' buffer in one window, and from then on never a
private buffer.  Returns FRAME."
  (interactive)
  (let ((frame (or frame (selected-frame))))
    (set-frame-parameter frame 'skewed-stream t)
    (skewed-stream--sync)
    (with-selected-frame frame
      (delete-other-windows)
      (switch-to-buffer (skewed-stream--buffer)))
    (skewed-stream-guard-frame frame)
    frame))

;;;###autoload
(defun skewed-stream-frame-off (&optional frame)
  "Stop treating FRAME (default: the selected frame) as a stream frame."
  (interactive)
  (set-frame-parameter (or frame (selected-frame)) 'skewed-stream nil)
  (skewed-stream--sync))

(provide 'skewed-stream)

;;; skewed-stream.el ends here
