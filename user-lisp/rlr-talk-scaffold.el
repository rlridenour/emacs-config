;;; rlr-talk-scaffold.el --- Scaffold a new lecture for ox-talk-slides -*- lexical-binding: t; -*-

;; Creates a new directory containing a slug-named Org file, ready for the
;; ox-talk exporters (HTML slides, iA Presenter, and handouts), and a
;; directory for handouts associated with the lecture.

;; Usage: M-x rlr/new-talk

(require 'seq)

(defvar rlr/talk-author
  "Dr. Ridenour, Department of Philosophy, Oklahoma Baptist University"
  "Author line for new lectures.  Each comma starts a new line on the slide.")

(defvar rlr/talk-logo ""
  "Logo for new lectures: an image file, or an empty string for none.
Use a full path, such as \"~/Pictures/logo-white.png\", so that it is found
from any directory.")

(defvar rlr/talk-theme "light"
  "Slide theme for new lectures: \"light\", \"dark\", or one of your own.")

(defvar rlr/talk-slug-stopwords
  '("a" "an" "the"
    "and" "but" "or" "nor" "for" "so" "yet"
    "in" "on" "at" "of" "to" "from" "by" "as" "with"
    "into" "onto" "upon" "over" "under" "about" "above" "below"
    "after" "before" "between" "among" "against" "through" "during"
    "without" "within" "per" "via")
  "Words dropped when generating a slug from a title.")

(defun rlr/talk-slugify (title)
  "Build a lowercase, hyphenated filename slug from TITLE.
Words of two letters or fewer, and words in `rlr/talk-slug-stopwords',
are dropped, unless the word is all numerals (e.g. \"1\"), which is
always kept."
  (let ((words (split-string (downcase title) "[^a-z0-9]+" t)))
    (mapconcat #'identity
               (seq-filter (lambda (w)
                             (or (string-match-p "\\`[0-9]+\\'" w)
                                 (and (> (length w) 2)
                                      (not (member w rlr/talk-slug-stopwords)))))
                           words)
               "-")))

(defun rlr/talk-org-template (title)
  "Return the contents of an Org file for a lecture titled TITLE."
  (format "#+TITLE: %s
#+AUTHOR: %s
#+LOGO: %s
#+SLIDE_THEME: %s
#+DATE: %s

"
          title rlr/talk-author rlr/talk-logo rlr/talk-theme
          (format-time-string "%B %-d, %Y")))

;;;###autoload
(defun rlr/new-talk (title dir)
  "Scaffold a new lecture called TITLE inside DIR.

Creates a subdirectory of DIR named after a slug derived from TITLE,
containing an Org file with the same name and a \"handouts\" directory,
and visits the Org file.  The slug is TITLE lower-cased and hyphenated,
without the words in `rlr/talk-slug-stopwords' or words of one or two
letters.  An existing Org file is never overwritten."
  (interactive
   (let ((dir (read-directory-name "Create in directory: " default-directory)))
     (list (read-string "Lecture title: ") dir)))
  (let ((slug (rlr/talk-slugify title)))
    (when (string-empty-p slug)
      (user-error "Title \"%s\" has no usable words for a filename" title))
    (let* ((project-dir (expand-file-name slug dir))
           (org-file (expand-file-name (concat slug ".org") project-dir)))
      (when (file-exists-p org-file)
        (user-error "File already exists: %s" org-file))
      (make-directory (expand-file-name "handouts" project-dir) t)
      (with-temp-file org-file
        (insert (rlr/talk-org-template title)))
      (find-file org-file)
      (goto-char (point-max))
      (message "Created lecture \"%s\" in %s" title project-dir))))

(provide 'rlr-talk-scaffold)
;;; rlr-talk-scaffold.el ends here
