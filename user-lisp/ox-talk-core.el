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
;;
;; A `cell' special block groups what belongs in one column.  The text after
;; "#+begin_cell" is its heading.

;;; Code:

(require 'cl-lib)
(require 'oc-basic)
(require 'org)
(require 'org-element)
(require 'ox)
(require 'subr-x)

(defgroup ox-talk nil
  "Export Org lectures as slides, notes, and handouts."
  :tag "Org Export Lecture"
  :group 'org-export)

(define-obsolete-variable-alias 'ox-ia-presenter-logo 'ox-talk-logo "0.2.0")
(defcustom ox-talk-logo nil
  "Default logo for the title slide: an image file or URL, or nil.
It may be followed by image options, as in \"~/logo.png :size cover\".
A \"#+logo:\" line in a file overrides this, and an empty one means no
logo."
  :type '(choice (const :tag "None" nil) string))

(define-obsolete-variable-alias 'ox-ia-presenter-layouts 'ox-talk-layouts "0.2.0")
(defcustom ox-talk-layouts
  '("Cover" "Title" "Section" "Default" "Split" "Grid" "Columns"
    "Title-and-Columns" "Caption" "Caption-Top" "Image")
  "Names for the :layout option, as iA Presenter spells them.
The linter warns about others.  These are the names in version 2.1.7."
  :type '(repeat string))

(define-obsolete-variable-alias 'ox-ia-presenter-image-options 'ox-talk-image-options "0.2.0")
(defcustom ox-talk-image-options
  '("size" "x" "y" "background" "filter" "opacity" "title" "alt" "class")
  "Options allowed on an \"#+attr_presenter:\" line.
The linter warns about others."
  :type '(repeat string))

(define-obsolete-variable-alias 'ox-ia-presenter-image-regexp 'ox-talk-image-regexp "0.2.0")
(defcustom ox-talk-image-regexp
  "\\.\\(?:png\\|jpe?g\\|gif\\|svg\\|webp\\|heic\\|tiff?\\|avif\\|mp4\\|mov\\|m4v\\)\\'"
  "Regexp matching the paths of files shown as images or video."
  :type 'regexp)

(defconst ox-talk-slide-options '("layout" "cells" "steps" "handout")
  "Options allowed on a \"#+begin_slide\" line.")

(defconst ox-talk--yes-or-no '("yes" "t" "true" "no" "nil" "false")
  "Values allowed for an option that is on or off.")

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

(defun ox-talk-yes-p (value)
  "Non-nil if VALUE, the string given for an option, means yes."
  (and (member value '("yes" "t" "true")) t))

(defun ox-talk-parse-title (title)
  "Return TITLE, a string or nil, as a list of Org objects."
  (and title
       (org-element-parse-secondary-string
        title (org-element-restriction 'headline))))

(defun ox-talk-cell-title (block)
  "Return the heading of the cell BLOCK as a list of Org objects, or nil.
It is the text after \"#+begin_cell\"."
  (ox-talk-parse-title
   (car (ox-talk-parse-slide-line (org-element-property :parameters block)))))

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
          :title (ox-talk-parse-title (car parsed))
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

;;; Building slides

(defun ox-talk-split-lines (value)
  "Split VALUE, the parsed value of a keyword, at each \"\\\\\\\\\".
Return a list of lists of objects."
  (let ((string (if (stringp value) value (org-element-interpret-data value))))
    ;; Splitting the text avoids reading \"\\\\Oklahoma\" as a LaTeX macro.
    (mapcar (lambda (s)
              (org-element-parse-secondary-string
               (string-trim (substring-no-properties s))
               (org-element-restriction 'keyword)))
            (split-string string "\\\\\\\\\\|\n" t "[ \t]+"))))

(defun ox-talk-author-lines (value)
  "Split VALUE, the parsed value of \"#+author:\", into a name and more lines.
It is split at each comma, or at each semicolon if there are any, so that a
line may have a comma in it.  A double backslash also starts a new line.
Return a list of lists of objects."
  (let ((string (if (stringp value) value (org-element-interpret-data value))))
    (ox-talk-split-lines
     (string-replace (if (string-search ";" string) ";" ",") "\n"
                     (string-replace "\n" " " string)))))

(defun ox-talk-paragraph (objects)
  "Return a paragraph element containing OBJECTS."
  (apply #'org-element-create 'paragraph nil objects))

(defun ox-talk-parse-logo (value)
  "Parse VALUE, the text of a \"#+logo:\" line.
Return a cons (PATH . OPTIONS), as `ox-talk-parse-slide-line' does, or
nil if there is no path.  The path may be written as an Org link."
  (pcase-let ((`(,path . ,options) (ox-talk-parse-slide-line value)))
    (when path
      (cons (replace-regexp-in-string
             "\\`\\[\\[\\(?:file:\\)?\\([^]]*\\)\\].*\\'\\|\\`file:" "\\1" path)
            options))))

(defun ox-talk-logo (value)
  "Return an element showing the logo described by VALUE, or nil."
  (pcase-let ((`(,path . ,options) (ox-talk-parse-logo value)))
    (when path
      (unless (assoc "size" options)
        (push '("size" . "contain") options))
      (org-element-create
       'special-block '(:type "talk-logo")
       (apply #'org-element-create 'paragraph
              (list :attr_presenter
                    (list (mapconcat (lambda (o) (format ":%s %s" (car o) (cdr o)))
                                     options " ")))
              (org-element-parse-secondary-string
               (if (string-match-p "\\`https?:" path) (format "[[%s]]" path)
                 (format "[[file:%s]]" path))
               '(link)))))))

(defun ox-talk-front (info)
  "Return the title slide's content for `ox-talk-classify', or nil.
INFO is the export state."
  (let* ((title (and (plist-get info :with-title) (plist-get info :title)))
         (author (and (plist-get info :with-author) (plist-get info :author)))
         (author (and author (ox-talk-author-lines author)))
         (date (and (plist-get info :with-date) (org-export-get-date info)))
         (subtitle (plist-get info :subtitle))
         (lines
          (cl-loop for (part . lines) in
                   `(("subtitle" . ,(and subtitle (ox-talk-split-lines subtitle)))
                     ("author" . ,(take 1 author))
                     ;; The department, school, and so on.
                     ("institute" . ,(cdr author))
                     ("date" . ,(and date (ox-talk-split-lines date))))
                   append (mapcar (lambda (line) (cons part line)) lines))))
    (when title
      (list :title (apply #'append
                          (cdr (cl-mapcan (lambda (l) (list '(" ") l))
                                          (ox-talk-split-lines title))))
            :content (append (mapcar (pcase-lambda (`(,part . ,line))
                                       (org-element-put-property
                                        (ox-talk-paragraph line) :talk-part part))
                                     lines)
                             (when-let* ((logo (ox-talk-logo
                                                (plist-get info :logo))))
                               (list logo)))))))

(defun ox-talk-container (type children &rest properties)
  "Return a special block of TYPE with PROPERTIES, containing CHILDREN."
  (apply #'org-element-create 'special-block
         (append (list :type type) properties)
         (mapcar #'org-element-extract children)))

(defun ox-talk-build-tree (tree _backend info)
  "Replace TREE with one that holds only slides and their notes.
Each child is a \"talk-slide\" block holding a \"talk-title\", a
\"talk-content\", and a \"talk-notes\" block.  Handout text is gone before
anything is converted.  INFO is the export state."
  (let ((slides (plist-get (ox-talk-classify tree (ox-talk-front info))
                           :slides)))
    (apply #'org-element-create 'org-data nil
           (mapcar
            (lambda (slide)
              (ox-talk-container
               "talk-slide"
               (list (ox-talk-container
                      "talk-title"
                      (and (plist-get slide :title)
                           (list (ox-talk-paragraph
                                  (plist-get slide :title)))))
                     (ox-talk-container
                      "talk-content" (plist-get slide :content))
                     (ox-talk-container
                      "talk-notes" (plist-get slide :notes)))
               :talk-slide slide))
            slides))))

(defun ox-talk-check-structure (info _backend)
  "Stop the export if a slide or note block is broken.
This looks at the buffer after include files have been added.  Return
INFO."
  (when-let* ((problems (ox-talk-structure-problems)))
    (user-error "Export stopped; these blocks would be lost (lines counted \
after includes):\n%s"
                (mapconcat (lambda (p) (format "line %d: %s" (car p) (cdr p)))
                           problems "\n")))
  info)

;;; Citations

(defun ox-talk-cite-author (entry)
  "Return the surnames of the authors of bibliography ENTRY."
  (let* ((raw (or (org-cite-basic--get-author entry nil 'raw) "Unknown"))
         (names (mapcar
                 (lambda (name)
                   (setq name (string-trim name))
                   (string-trim
                    (cond ((string-match "\\`{\\(.*\\)}\\'" name) (match-string 1 name))
                          ((string-match "," name) (substring name 0 (match-beginning 0)))
                          (t (car (last (split-string name)))))
                    "{" "}"))
                 (split-string (substring-no-properties raw)
                               "[ \t\n]+and[ \t\n]+" t))))
    (pcase names
      (`(,one) one)
      (`(,one ,two) (format "%s and %s" one two))
      (_ (format "%s et al." (car names))))))

(defun ox-talk-cite-reference (reference style info)
  "Format a citation REFERENCE in STYLE, a string or nil.
INFO is the export state."
  (let* ((key (org-element-property :key reference))
         (entry (org-cite-basic--get-entry key info))
         (affix (lambda (property)
                  (string-trim (org-export-data
                                (org-element-property property reference) info))))
         (prefix (funcall affix :prefix))
         (suffix (funcall affix :suffix))
         (tail (cond ((string-empty-p suffix) "")
                     ((string-match-p "\\`[,;:]" suffix) suffix)
                     (t (concat ", " suffix))))
         author year)
    (if (null entry)
        (progn (message "Citation key not found: %s" key)
               (setq author (concat "??" key) year ""))
      (setq author (ox-talk-cite-author entry)
            year (or (org-string-nw-p
                      (org-export-data (org-cite-basic--get-year entry info) info))
                     "n.d.")))
    ;; Escape it as the current backend does; the HTML handout uses this too.
    (setq author (org-export-data author info))
    (concat (if (string-empty-p prefix) "" (concat prefix " "))
            (pcase style
              ((or "text" "t") (format "%s (%s%s)" author year tail))
              ((or "author" "a") (concat author tail))
              ((or "noauthor" "na") (concat year tail))
              (_ (concat (string-trim (concat author " " year)) tail))))))

(defun ox-talk-cite-citation (citation style _backend info)
  "Format CITATION for a slide or note.
STYLE is a pair of strings or nil.  INFO is the export state."
  (let* ((style (car style))
         (affix (lambda (property)
                  (string-trim (org-export-data
                                (org-element-property property citation) info))))
         (body (string-trim
                (string-join
                 (seq-remove #'string-empty-p
                       (list (funcall affix :prefix)
                             (mapconcat
                              (lambda (r)
                                (ox-talk-cite-reference r style info))
                              (org-cite-get-references citation) "; ")
                             (funcall affix :suffix)))
                 " "))))
    (cond ((member style '("nocite" "n")) nil)
          ((member style '("text" "t" "author" "a")) body)
          (t (format "(%s)" body)))))

;;; Checks

(defun ox-talk-image-p (link)
  "Non-nil if LINK shows an image or video: no description, right extension."
  (and (null (org-element-contents link))
       (member (org-element-property :type link) '("file" "http" "https"))
       (let ((case-fold-search t))
         (string-match-p ox-talk-image-regexp
                         (org-element-property :path link)))))

(defun ox-talk-exported-p (element)
  "Non-nil if ELEMENT is not under a headline that is left out."
  (not (org-element-lineage-map element
           (lambda (h) (or (org-element-property :commentedp h)
                           (seq-intersection (org-element-property :tags h)
                                             org-export-exclude-tags)))
         'headline nil t)))

(defun ox-talk-block-above (element)
  "Return \"slide\" or \"note\" for the innermost such block around ELEMENT."
  (org-element-lineage-map element
      (lambda (b) (cond ((ox-talk-block-p b "slide") "slide")
                        ((ox-talk-block-p b "note") "note")))
    'special-block nil t))

(defun ox-talk-logo-warnings ()
  "Return lint findings about the logo of the current buffer."
  (let* ((keyword (cdr (assoc "LOGO" (org-collect-keywords '("LOGO")))))
         (value (if keyword (car (last keyword)) ox-talk-logo))
         (line (save-excursion
                 (goto-char (point-max))
                 (let ((case-fold-search t))
                   (if (re-search-backward "^[ \t]*#\\+logo:" nil t)
                       (line-number-at-pos) 1))))
         (warn-about (lambda (&rest args) (list line 'warning (apply #'format args)))))
    (pcase-let ((`(,path . ,options) (ox-talk-parse-logo value)))
      (when path
        (delq nil
              (cons
               (cond
                ((not (let ((case-fold-search t))
                        (string-match-p ox-talk-image-regexp path)))
                 (funcall warn-about "Logo is not a known type of image: %s" path))
                ((not (or (string-match-p "\\`https?:" path) (file-exists-p path)))
                 (funcall warn-about "Missing logo: %s" path)))
               (mapcar (lambda (o)
                         (unless (member (car o) ox-talk-image-options)
                           (funcall warn-about "Unknown image option :%s" (car o))))
                       options)))))))

(defun ox-talk-institute-warnings ()
  "Return lint findings about \"#+institute:\" lines, which are not used."
  (let ((case-fold-search t) found)
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward "^[ \t]*#\\+institute:[ \t]*[^ \t\n]" nil t)
        (push (list (line-number-at-pos) 'warning
                    "\"#+institute:\" is not used; add it to \"#+author:\", after a comma")
              found)))
    (nreverse found)))

(defun ox-talk-element-warnings (element)
  "Return a list of warnings about ELEMENT that concern every slide exporter."
  (let ((type (org-element-type element))
        (within (ox-talk-block-above element))
        warnings)
    (cl-flet ((warn-about (format &rest args)
                (push (apply #'format format args) warnings)))
      (when (and (equal within "slide") (eq type 'link)
                 (ox-talk-image-p element)
                 (string= (org-element-property :type element) "file")
                 (not (file-exists-p (org-element-property :path element))))
        (warn-about "Missing image: %s" (org-element-property :path element)))
      (when (and (equal within "slide") (eq type 'paragraph))
        (cl-loop for (key) on (org-export-read-attribute :attr_presenter element)
                 by #'cddr
                 for name = (substring (symbol-name key) 1)
                 unless (member name ox-talk-image-options)
                 do (warn-about "Unknown image option :%s" name)))
      (cl-loop for (key value) on (org-export-read-attribute :attr_slides element)
               by #'cddr
               for name = (substring (symbol-name key) 1)
               do (cond
                   ((not (member name '("step" "steps")))
                    (warn-about "Unknown option :%s on an attr_slides line" name))
                   ((not (member (or value "nil") ox-talk--yes-or-no))
                    (warn-about "Option :%s should be yes or no, not %s" name value))
                   ((and (string= name "steps") (not (eq type 'plain-list)))
                    (warn-about "Option :steps is for lists; use :step yes to show \
this as one piece"))))
      (when (ox-talk-block-p element "slide")
        (when within
          (warn-about "Slide block inside a %s block; it makes no slide of its own"
                      within))
        (pcase-dolist (`(,name . ,value)
                       (cdr (ox-talk-parse-slide-line
                             (org-element-property :parameters element))))
          (cond
           ((not (member name ox-talk-slide-options))
            (warn-about "Unknown slide option :%s" name))
           ((and (string= name "layout")
                 (not (member-ignore-case value ox-talk-layouts)))
            (warn-about "Unknown layout: %s" value))
           ((and (member name '("cells" "steps"))
                 (not (member value ox-talk--yes-or-no)))
            (warn-about "Option :%s should be yes or no, not %s" name value))))))
    (nreverse warnings)))

(defun ox-talk-lint-buffer (check)
  "Return the problems in the current Org buffer.
The value is a list of (LINE SEVERITY MESSAGE) in buffer order, where
SEVERITY is `error' if the export must stop, or `warning'.  CHECK is a
function that returns the warnings about one element, a list of strings;
it should include those of `ox-talk-element-warnings'."
  (org-with-wide-buffer
   ;; Collected in reverse, like the ones pushed below.
   (let ((found (reverse
                 (append (mapcar (lambda (p) (list (car p) 'error (cdr p)))
                                 (ox-talk-structure-problems))
                         (ox-talk-institute-warnings)
                         (ox-talk-logo-warnings)))))
     (org-element-map (org-element-parse-buffer)
         '(special-block paragraph link table src-block example-block fixed-width
                         latex-environment latex-fragment footnote-reference
                         plain-list quote-block verse-block center-block
                         keyword export-block export-snippet)
       (lambda (element)
         (when (ox-talk-exported-p element)
           (dolist (warning (funcall check element))
             (push (list (line-number-at-pos
                          (or (org-element-post-affiliated element)
                              (org-element-begin element)))
                         'warning warning)
                   found)))))
     (sort (nreverse found) (lambda (a b) (< (car a) (car b)))))))

(defun ox-talk-show-problems (problems name-of-buffer)
  "Show PROBLEMS, from `ox-talk-lint-buffer', with clickable lines.
NAME-OF-BUFFER is the buffer to show them in."
  (let* ((source (buffer-file-name (buffer-base-buffer)))
         (name (if source (file-name-nondirectory source) (buffer-name)))
         (directory default-directory)
         (lines (mapcar (pcase-lambda (`(,line ,severity ,text))
                          (format "%s:%d: %s: %s" name line severity text))
                        problems)))
    (if noninteractive
        (mapc (lambda (line) (message "%s" line)) lines)
      (with-current-buffer (get-buffer-create name-of-buffer)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (setq default-directory directory)
          (insert (string-join lines "\n") "\n")
          (goto-char (point-min))
          (compilation-mode))
        (display-buffer (current-buffer))))))

(defun ox-talk-stop-on-errors (problems)
  "Signal an error if one of PROBLEMS must stop the export."
  (when-let* ((errors (seq-filter (lambda (p) (eq (nth 1 p) 'error)) problems)))
    (user-error "Export stopped: %d broken slide or note block problem(s), \
first on line %d"
                (length errors) (caar errors))))

;;; Helpers for exporters

(defun ox-talk-text (data)
  "Return DATA, a list of Org objects, as a plain string."
  (string-trim (substring-no-properties (org-element-interpret-data data))))

(defun ox-talk-add-header-rule (table)
  "Mark the first row of TABLE as its header, as on the slide."
  (let ((rows (org-element-contents table)))
    (when (and (eq (org-element-property :type table) 'org)
               (cdr rows)
               (not (seq-some (lambda (r) (eq (org-element-property :type r) 'rule))
                              rows)))
      (org-element-insert-before
       (org-element-create 'table-row (list :type 'rule)) (cadr rows)))))

(defun ox-talk-table-cookies (table)
  "Return an alist of (COLUMN . ALIGNMENT) from TABLE's <l>, <c>, <r> cells."
  (let (found)
    (dolist (row (org-element-contents table) found)
      (cl-loop for cell in (org-element-contents row)
               for column from 0
               for text = (string-trim
                           (org-element-interpret-data
                            (org-element-contents cell)))
               when (string-match "\\`<\\([lcr]\\)[0-9]*>\\'" text)
               do (push (cons column (match-string 1 text)) found)))))

(defun ox-talk-math (element)
  "Return the math in ELEMENT, a fragment or environment.
The value is a cons (DISPLAY-P . LATEX), without delimiters."
  (let ((value (string-trim (org-element-property :value element)))
        (case-fold-search nil))
    (cond
     ((eq (org-element-type element) 'latex-environment)
      (pcase-dolist (`(,from . ,to) '(("align" . "aligned") ("gather" . "gathered")))
        (setq value (replace-regexp-in-string
                     (format "\\\\\\(begin\\|end\\){%s\\*?}" from)
                     (format "\\\\\\1{%s}" to) value)))
      (cons t (string-trim
               (replace-regexp-in-string
                "\\\\\\(?:begin\\|end\\){\\(?:equation\\|displaymath\\)\\*?}"
                "" value))))
     ((string-match-p "\\`\\(?:\\\\\\[\\|\\$\\$\\)" value)
      (cons t (string-trim (substring value 2 -2))))
     ((string-prefix-p "\\(" value)
      (cons nil (string-trim (substring value 2 -2))))
     ((string-prefix-p "$" value) (cons nil (substring value 1 -1)))
     (t (cons nil value)))))

(defun ox-talk-curl-quotes (title)
  "Return TITLE, a list of objects, with curly quotation marks.
Org does this only for text in the document itself."
  (mapcar (lambda (object)
            (if (not (stringp object)) object
              (setq object (replace-regexp-in-string
                            "\\(\\`\\|[[:space:]([]\\)\"" "\\1“" object))
              (setq object (replace-regexp-in-string
                            "\\(\\`\\|[[:space:]([]\\)'" "\\1‘" object))
              (string-replace "'" "’" (string-replace "\"" "”" object))))
          title))

(provide 'ox-talk-core)
;;; ox-talk-core.el ends here
