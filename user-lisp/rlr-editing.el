;;; rlr-editing.el -*- lexical-binding: t; -*-

;; Use C-c d d to insert Month, Day Year and C-c d s to insert YYYYMMDD date string.

(defun insert-date-string ()
  "Insert current date yyyymmdd."
  (interactive)
  (insert (format-time-string "%Y%m%d")))

(defun insert-standard-date ()
  "Inserts standard date time string."
  (interactive)
  (insert (format-time-string "%B %e, %Y")))

(defun insert-blog-date ()
  (interactive)
  (insert (format-time-string "%Y-%m-%d-")))

(bind-keys
 ("C-c d s" . insert-date-string)
 ("C-c d d" . insert-standard-date)
 ("C-c d b" . insert-blog-date))

;; Convert paragraph to single sentence per line.

(defun rr/wrap-at-sentences ()
  "Fills the current paragraph, but starts each sentence on a new line."
  (interactive)
  (save-excursion
    (mark-paragraph)
    (goto-char (region-beginning))
    (let ((end-of-paragraph (region-end))
          (use-hard-newlines t))
      (while (< (point) end-of-paragraph)
        (forward-sentence)
        (just-one-space)
        (delete-char -1)
        (insert "\n")))))

;; Convert DOS line-endings to UNIX.

(defun dos2unix ()
  "Replace DOS eolns CR LF with Unix eolns CR"
  (interactive)
  (goto-char (point-min))
  (while (search-forward (string ?\C-m) nil t) (replace-match "\n")))

;; Delete extra blank lines in buffer.

(defun delete-extra-blank-lines ()
  "Collapse runs of blank lines into a single blank line."
  (interactive)
  (save-excursion
    (goto-char (point-min))
    (while (re-search-forward "^\n\n+" nil t)
      (replace-match "\n"))))

;; Insert unicode symbols, used in hydras for writing short logic and math formulas for web posts.

(defun rr/insert-unicode (unicode-name)
  "Same as C-x 8 enter UNICODE-NAME."
  (insert-char (gethash unicode-name (ucs-names))))

;; Make open-line behave like Vim, from https://www.reddit.com/r/emacs/comments/1l21cgo/fortnightly_tips_tricks_and_questions_20250603/

(defun open-line (n)
  "Replacing builtin function"
  (interactive "*p")
  (end-of-line)
  (newline n))

(defun open-line-above (n)
  (interactive "*p")
  (beginning-of-line)
  (newline n)
  (forward-line -1))

(bind-key "C-S-o" 'open-line-above)

				; Set the mark at a location without highlighting anything with C-`. This is useful for marking locations for easy return. From https://www.masteringemacs.org/article/fixing-mark-commands-transient-mark-mode. Use M-` to bring up the list of marks with =consult-mark=.

(defun push-mark-no-activate ()
  "Pushes `point' to `mark-ring' and does not activate the region
       Equivalent to \\[set-mark-command] when \\[transient-mark-mode] is disabled"
  (interactive)
  (push-mark (point) t nil)
  (message "Pushed mark to ring"))

(bind-key "C-`" 'push-mark-no-activate)
(bind-key "M-`" 'consult-mark)

;; Copy current line and append it to the end of the buffer. Useful for collecting list of research resources to get.

(defun my/append-line-to-end ()
  "Copy the current line and append it to the end of the buffer.
Point stays where it was."
  (interactive)
  (let ((line (buffer-substring-no-properties
	     (line-beginning-position) (line-end-position))))
    (save-excursion
      (goto-char (point-max))
      (unless (bolp) (insert "\n"))
      (insert line "\n"))))

(defun my/append-line-and-kill ()
  "Copy the current line and append it to the end of the buffer.
Point stays where it was."
  (interactive)
  (let ((line (buffer-substring-no-properties
	     (line-beginning-position) (line-end-position))))
    (kill-line)
    (save-excursion
      (goto-char (point-max))
      (unless (bolp) (insert "\n"))
      (insert line "\n"))))

(provide 'rlr-editing)
;;; rlr-editing.el ends here
