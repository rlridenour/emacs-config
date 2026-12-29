;;; ox-talk-core.el --- Sort an Org lecture into slides, notes, and handout -*- lexical-binding: t; -*-

;; Author: Randy Ridenour
;; Package-Requires: ((emacs "29.1") (org "9.7"))
;; Keywords: outlines, text

;;; Commentary:

;; One Org file can hold three streams of text: slides, speaker notes, and
;; handout text.  This library sorts a parsed Org document into those
;; streams.  It knows nothing about any output format, so that several
;; exporters can share it.
;;
;; The entry point is `ox-talk-classify'.  The rules:
;;
;; - Front matter (title and so on) makes a title slide.
;; - A level 1 headline makes a section slide and a level 2 headline a
;;   subsection slide, unless the headline itself is tagged :noslide:.
;; - Each `slide' special block makes a slide, at any depth.
;; - A `note' special block belongs to the nearest slide before it.  Inside
;;   a `slide' block, it belongs to that slide.
;; - Everything else is handout text.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'org-element)
(require 'subr-x)

(defconst ox-talk-noslide-tag "noslide"
  "Tag that stops a level 1 or 2 headline from making a slide.")

(defun ox-talk-block-p (element type)
  "Non-nil if ELEMENT is a special block of TYPE, a lower-case string."
  (and (eq (org-element-type element) 'special-block)
       (string= (downcase (org-element-property :type element)) type)))

(defun ox-talk-parse-slide-line (parameters)
  "Parse PARAMETERS, the text after \"#+begin_slide\".
Return a cons (TITLE . OPTIONS).  TITLE is a string or nil.  OPTIONS is
an alist of (NAME . VALUE) strings, in order; a name with no value has
the value \"\"."
  (let* ((text (string-trim (or parameters "")))
         (key-re "\\(?:\\`\\|[ \t]\\):\\([A-Za-z][-_A-Za-z0-9]*\\)\\(?:[ \t]+\\|\\'\\)")
         (start (string-match key-re text))
         (title (string-trim (substring text 0 start)))
         options)
    (while start
      (let* ((name (match-string 1 text))
             (value-start (match-end 0))
             ;; Step back one so the space before the next key can match.
             (next (string-match key-re text (max (1- value-start) (1+ start))))
             (value (string-trim
                     (substring text value-start
                                (max value-start (or next (length text)))))))
        (when (string-match "\\`\"\\(.*\\)\"\\'" value)
          (setq value (match-string 1 value)))
        ;; `string-trim' and the match above clobber the match data.
        (setq start (and next (string-match key-re text next)))
        (push (cons (downcase name) value) options)))
    (cons (and (not (string-empty-p title)) title)
          (nreverse options))))

(defun ox-talk-option (slide name)
  "Return the value of option NAME, a string, in SLIDE."
  (cdr (assoc name (plist-get slide :options))))

(defun ox-talk--slide-from-block (block)
  "Return a slide plist for the slide special block BLOCK.
Notes nested in BLOCK are taken out of its content."
  (let* ((parsed (ox-talk-parse-slide-line
                  (org-element-property :parameters block)))
         (nested (org-element-map (org-element-contents block) 'special-block
                   (lambda (b) (and (ox-talk-block-p b "note") b))
                   nil nil 'special-block)))
    ;; The no-recursion argument above skips the inside of special blocks,
    ;; so a note directly inside the slide is found once, and only once.
    (mapc #'org-element-extract nested)
    (list :kind 'slide
          :title (and (car parsed)
                      (org-element-parse-secondary-string
                       (car parsed) (org-element-restriction 'headline)))
          :options (cdr parsed)
          :content (org-element-contents block)
          :notes (mapcan (lambda (n) (copy-sequence (org-element-contents n)))
                         nested)
          :element block)))

(defun ox-talk-classify (tree &optional front)
  "Sort TREE, a parsed Org document, into slides and handout text.

FRONT, if non-nil, is a plist describing the title slide: :title is a
list of objects and :content a list of elements.

Return a plist with two properties.

:slides is a list of slides in document order.  Each is a plist:
  :kind     `title', `section', `subsection', or `slide'
  :title    list of Org objects, or nil
  :options  alist of strings from the \"#+begin_slide\" line
  :content  list of elements the audience sees
  :notes    list of elements only the speaker sees
  :element  the headline or block it came from; nil for the title slide

:handout is the list of remaining elements in document order.  Headlines
are not included; find them with `org-element-lineage'.

A slide or note block buried in another element, such as a list item, is
found too, but it also stays inside that handout element.

TREE is modified: notes nested in slide blocks are removed from them."
  (let ((slides (and front
                     (list (list :kind 'title
                                 :title (plist-get front :title)
                                 :options nil
                                 :content (plist-get front :content)
                                 :notes nil
                                 :element nil))))
        handout)
    (cl-labels
        ((add-note
           (block)
           ;; A note before any slide, in a document without front matter,
           ;; still needs a slide to belong to.
           (unless slides
             (push (list :kind 'title :title nil :options nil
                         :content nil :notes nil :element nil)
                   slides))
           (plist-put (car slides) :notes
                      (append (plist-get (car slides) :notes)
                              (org-element-contents block))))
         (walk
           (element)
           (cond
            ((eq (org-element-type element) 'headline)
             (let ((level (org-element-property :level element)))
               (when (and (<= level 2)
                          (not (member ox-talk-noslide-tag
                                       (org-element-property :tags element))))
                 (push (list :kind (if (= level 1) 'section 'subsection)
                             :title (org-element-property :title element)
                             :options nil :content nil :notes nil
                             :element element)
                       slides)))
             (mapc #'walk (org-element-contents element)))
            ((eq (org-element-type element) 'section)
             (mapc #'walk (org-element-contents element)))
            ((ox-talk-block-p element "slide")
             (push (ox-talk--slide-from-block element) slides))
            ((ox-talk-block-p element "note")
             (add-note element))
            (t
             (push element handout)
             (mapc #'walk
                   (org-element-map (org-element-contents element)
                       'special-block
                     (lambda (b)
                       (and (or (ox-talk-block-p b "slide")
                                (ox-talk-block-p b "note"))
                            b))
                     nil nil 'special-block))))))
      (mapc #'walk (org-element-contents tree)))
    (list :slides (nreverse slides) :handout (nreverse handout))))

;;; Structural problems

;; Org drops a block from the parse tree when it contains a headline or is
;; never closed.  Only the raw text can show these mistakes.

(defun ox-talk-structure-problems ()
  "Return the broken slide and note blocks in the current buffer.
The value is a list of (LINE . MESSAGE), in buffer order."
  (let ((case-fold-search t)
        (verbatim '("src" "example" "export" "comment"))
        stack problems)
    (cl-flet ((report (line format &rest args)
                (push (cons line (apply #'format format args)) problems))
              (talk-p (entry) (member (car entry) '("slide" "note"))))
      (org-with-wide-buffer
       (goto-char (point-min))
       (while (re-search-forward
               "^\\(?:\\(\\*+\\)[ \t]\\|[ \t]*#\\+\\(begin\\|end\\)_\\(\\S-+\\)\\)"
               nil t)
         (let ((line (line-number-at-pos (match-beginning 0)))
               (stars (match-string 1))
               (beginp (and (match-string 2)
                            (string= (downcase (match-string 2)) "begin")))
               (type (and (match-string 3) (downcase (match-string 3)))))
           (cond
            (stars
             (let ((open (seq-find #'talk-p stack)))
               (cond
                ((null open) (setq stack nil))
                ;; The block does close further on: a headline inside it.
                ((save-excursion
                   (and (re-search-forward
                         (format "^[ \t]*#\\+\\(begin\\|end\\)_%s\\_>" (car open))
                         nil t)
                        (string= (downcase (match-string 1)) "end")))
                 (report line "Headline inside a %s block (opened on line %d); \
put the title on the #+begin_slide line"
                         (car open) (cdr open)))
                (t
                 (dolist (entry (seq-filter #'talk-p stack))
                   (report (cdr entry) "Unclosed %s block" (car entry)))
                 (setq stack nil)))))
            ;; Inside a source block and the like, only its end counts.
            ((and stack (member (caar stack) verbatim))
             (when (and (not beginp) (string= type (caar stack)))
               (pop stack)))
            (beginp (push (cons type line) stack))
            ((assoc type stack)
             (while (not (string= (caar stack) type))
               (let ((entry (pop stack)))
                 (when (talk-p entry)
                   (report (cdr entry) "Unclosed %s block" (car entry)))))
             (pop stack))
            ((member type '("slide" "note"))
             (report line "#+end_%s without #+begin_%s" type type)))))
       (dolist (entry stack)
         (when (talk-p entry)
           (report (cdr entry) "Unclosed %s block" (car entry))))))
    (sort (nreverse problems) (lambda (a b) (< (car a) (car b))))))

(provide 'ox-talk-core)
;;; ox-talk-core.el ends here
