;;; rlr-exam.el --- Exam question database helpers for Org mode -*- lexical-binding: t; -*-

;;; Commentary:

;; Helpers for working with an Org file that holds a database of exam
;; questions.  Questions are column-0 enumerated items ("1. ...") under
;; section headings, with indented multiple-choice options ("1) ...").

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org)

(defun rlr-exam--question-bounds ()
  "Return (BEG . END) of the enumerated question at point.
A question starts at a column-0 \"N. \" line and runs to the next
question or heading.  END excludes trailing blank lines."
  (save-excursion
    (let ((orig (point)) beg end)
      (end-of-line)
      (unless (re-search-backward "^[0-9]+\\. " nil t)
        (user-error "Point is not in a question"))
      (setq beg (point))
      (when (save-excursion (goto-char orig)
                            (re-search-backward "^\\*+ " beg t))
        (user-error "Point is not in a question"))
      (forward-line 1)
      (setq end (if (re-search-forward "^\\(?:[0-9]+\\. \\|\\*+ \\)" nil t)
                    (match-beginning 0)
                  (point-max)))
      (goto-char end)
      (skip-chars-backward " \t\n")
      (cons beg (min (point-max) (1+ (point)))))))

(defun rlr-exam--renumber-section (pos)
  "Renumber column-0 \"N. \" questions in the section whose heading is at POS."
  (save-excursion
    (goto-char pos)
    (let ((end (save-excursion (outline-next-heading) (copy-marker (point))))
          (n 0))
      (forward-line 1)
      (while (re-search-forward "^[0-9]+\\. " end t)
        (replace-match (format "%d. " (cl-incf n)) t t))
      (set-marker end nil))))

;;;###autoload
(defun rlr/move-mcq-to-section ()
  "Move the question at point to the end of another section.
Prompts with all headings in the buffer; type to narrow, RET to move.
Both the source and target sections are renumbered afterwards."
  (interactive)
  (let* ((bounds (rlr-exam--question-bounds))
         (targets (org-with-wide-buffer
                   (org-map-entries
                    (lambda ()
                      (cons (string-join (org-get-outline-path t) "/")
                            (point-marker))))))
         (src (save-excursion (org-back-to-heading t) (point-marker)))
         (choice (completing-read "Move question to section: "
                                  (mapcar #'car targets) nil t))
         (dest (cdr (assoc choice targets))))
    (when (= (marker-position dest) (marker-position src))
      (user-error "Question is already in that section"))
    (let ((text (buffer-substring (car bounds) (cdr bounds)))
          ;; Marks where the question was, so point stays in the source
          ;; section (on the question that now occupies the old spot).
          (here (copy-marker (car bounds))))
      (delete-region (car bounds) (cdr bounds))
      (save-excursion
        (goto-char dest)
        (outline-next-heading)          ; start of next heading, or point-max
        (skip-chars-backward " \t\n")   ; end of last non-blank line
        (insert "\n" (string-trim-right text)))
      (rlr-exam--renumber-section src)
      (rlr-exam--renumber-section dest)
      (goto-char here)
      (set-marker here nil)
      (set-marker src nil)
      (set-marker dest nil)
      (message "Moved question to \"%s\"" choice))))

;;;###autoload
(defun rlr/copy-mcq ()
  "Copy the multiple choice question at point to the adjacent window's buffer."
  (interactive)
  (let* ((bounds (rlr-exam--question-bounds))
         (text (buffer-substring-no-properties (car bounds) (cdr bounds)))
         (target-window (next-window)))
    (when (eq target-window (selected-window))
      (user-error "No adjacent window found"))
    (with-selected-window target-window
      (save-excursion
        (goto-char (point-max))
        (unless (bolp) (insert "\n"))
        (insert (string-trim-right text) "\n")))))

;;;###autoload
(defun rlr/delete-mcq-at-point ()
  "Delete the multiple choice question at point, including all its choices."
  (interactive)
  (let ((bounds (rlr-exam--question-bounds)))
    (kill-region (car bounds) (cdr bounds)))
  (org-list-repair))

(provide 'rlr-exam)
;;; rlr-exam.el ends here
