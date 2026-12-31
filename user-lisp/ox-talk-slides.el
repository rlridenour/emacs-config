;;; ox-talk-slides.el --- Export Org lectures as HTML slides -*- lexical-binding: t; -*-

;; Author: Randy Ridenour
;; Package-Requires: ((emacs "29.1") (org "9.7"))
;; Keywords: outlines, text

;;; Commentary:

;; Makes one HTML file from the slides of an Org lecture.  Everything it needs
;; is inside it: images, style, script, and, if there is math, KaTeX.  See
;; `ox-talk-core' for how a lecture is sorted.  Handout text is removed before
;; anything is converted.
;;
;; There are two files.  NAME-slides.html has no speaker notes: they are removed
;; before conversion too, so it is safe to post.  NAME-presenter.html has them,
;; and is for presenting: "S" opens a second window with the notes.  They are
;; in `template' elements, which a browser never displays.
;;
;; The style sheets and the script are ordinary files in slides/, packed into
;; `ox-talk-slides-assets' by slides/build.el.
;;
;; A theme is a style sheet, chosen with "#+slide_theme: NAME".  "light" and
;; "dark" are built in; `ox-talk-slides-copy-theme' makes one to edit.
;; `ox-talk-slides-check' lists the slides that have too much on them.
;;
;; To show things one at a time:
;;
;; - ":steps yes" on the "#+begin_slide" line, for every list on the slide
;; - "#+attr_slides: :steps yes" above a list, for that list
;; - "#+attr_slides: :step yes" above anything, to show it as one piece

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'oc)
(require 'ox-html)
(require 'ox-talk-core)
(require 'ox-talk-slides-assets)
(require 'url)

(defgroup ox-talk-slides nil
  "Export Org lectures as HTML slides."
  :tag "Org Export Slides"
  :group 'org-export)

(defcustom ox-talk-slides-suffix "-slides"
  "Text added to the Org file's name to make the name of the slides."
  :type 'string)

(defcustom ox-talk-slides-presenter-suffix "-presenter"
  "Text added to the Org file's name for the file with speaker notes."
  :type 'string)

(defcustom ox-talk-slides-image-size 2400
  "Longest side, in pixels, of an image in the slides.
Larger ones are scaled down, if `sips' or ImageMagick is installed."
  :type 'integer)

(defcustom ox-talk-slides-theme "light"
  "Theme for slides whose file has no \"#+slide_theme:\" line.
It is the name of a style sheet in `ox-talk-slides-theme-directory',
without \".css\", or else a built-in theme: \"light\" or \"dark\".  It may also
be the name of a file ending in \".css\", relative to the lecture."
  :type 'string)

(defcustom ox-talk-slides-theme-directory
  (locate-user-emacs-file "slide-themes/")
  "Folder for your own themes, which are CSS files.
Make one with \\[ox-talk-slides-copy-theme]."
  :type 'directory)

(defcustom ox-talk-slides-chrome nil
  "Program that `ox-talk-slides-check' measures slides with.
It must be Google Chrome or a browser made from Chromium.  If nil, look
for one in the usual places."
  :type '(choice (const :tag "Find it" nil) file))

(defconst ox-talk-slides--themes
  `(("light" . ,ox-talk-slides-light-css) ("dark" . ,ox-talk-slides-dark-css))
  "The built-in themes, as (NAME . CSS).")

(defconst ox-talk-slides--filters
  '(("grayscale" . "grayscale(1)") ("sepia" . "sepia(1)") ("blur" . "blur(12px)")
    ("darken" . "brightness(0.5)") ("lighten" . "brightness(1.5)")
    ("invert" . "invert(1)"))
  "CSS for the names that the image option :filter accepts.")

(defconst ox-talk-slides--cell-layouts
  '("columns" "split" "grid" "title-and-columns" "caption" "caption-top")
  "Layouts whose slides are divided into cells.")

;;; Preparing the document

(defun ox-talk-slides--copy (datum)
  "Return a copy of DATUM and everything in it.
`org-element-copy' leaves the parts attached to the original, so that a
citation would be filled in there and not in the copy."
  (if (stringp datum) (copy-sequence datum)
    (apply #'org-element-adopt
           (org-element-set-contents (org-element-copy datum))
           (mapcar #'ox-talk-slides--copy (org-element-contents datum)))))

(defun ox-talk-slides--part (slide type)
  "Return the child of SLIDE that is a special block of TYPE, or nil."
  (seq-find (lambda (e) (ox-talk-block-p e type)) (org-element-contents slide)))

(defun ox-talk-slides--footnotes (parts definitions)
  "Number the footnotes in PARTS, and return their texts as a container.
PARTS is a list of blocks.  DEFINITIONS is an alist of (LABEL .
ELEMENTS).  Return nil if there are none."
  (let ((count 0) seen notes)
    (org-element-map parts 'footnote-reference
      (lambda (reference)
        (let* ((label (org-element-property :label reference))
               (number (cdr (assoc label seen)))
               (text (or (org-element-contents reference)
                         (cdr (assoc label definitions)))))
          (unless (and label number)
            (setq number (cl-incf count))
            (push (cons label number) seen)
            (unless text (message "Slides: footnote not defined: %s" label))
            (push (apply #'org-element-create 'special-block
                         (list :type "talk-footnote" :talk-number number)
                         (mapcar #'ox-talk-slides--copy text))
                  notes))
          (org-element-put-property reference :talk-number number)
          (apply #'org-element-set-contents reference nil))))
    (when notes
      (apply #'org-element-create 'special-block '(:type "talk-footnotes")
             (nreverse notes)))))

(defun ox-talk-slides--mark-lines (_backend)
  "Give each line in this buffer its number, as a text property.
Export works on a copy, where included files and macros move the lines."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (let ((line 1))
        (while (not (eobp))
          (put-text-property (point) (min (point-max) (1+ (line-end-position)))
                             'ox-talk-slides-line line)
          (setq line (1+ line))
          (forward-line))))))

(defun ox-talk-slides--line (slide)
  "Return the line in the Org file that the \"talk-slide\" block SLIDE is from.
For text from an included file, return the line that includes it."
  (let* ((element (plist-get (org-element-property :talk-slide slide) :element))
         (position (and element (or (org-element-post-affiliated element)
                                    (org-element-begin element)))))
    (or (and position
             (or (get-text-property position 'ox-talk-slides-line)
                 (let ((before (if (and (> position (point-min))
                                        (get-text-property (1- position)
                                                           'ox-talk-slides-line))
                                   position
                                 (previous-single-property-change
                                  position 'ox-talk-slides-line))))
                   (and before (> before (point-min))
                        (when-let* ((line (get-text-property
                                           (1- before) 'ox-talk-slides-line)))
                          (1+ line))))))
        1)))

(defun ox-talk-slides--prepare (tree backend info)
  "Replace TREE with one that holds only slides.
Their notes are removed, unless INFO has the property :talk-notes.
BACKEND and INFO are as in `org-export-filter-parse-tree-functions'."
  (plist-put info :talk-images (list 'images))
  (org-export-insert-image-links tree info org-html-inline-image-rules)
  (let* ((definitions
          (org-element-map tree 'footnote-definition
            (lambda (d) (cons (org-element-property :label d)
                              (org-element-contents d)))))
         (inline
          ;; An inline footnote may be used again by its label.
          (org-element-map tree 'footnote-reference
            (lambda (r) (and (org-element-property :label r)
                             (org-element-contents r)
                             (cons (org-element-property :label r)
                                   (mapcar #'ox-talk-slides--copy
                                           (org-element-contents r)))))))
         (definitions (append definitions inline))
         (tree (ox-talk-build-tree tree backend info)))
    (dolist (slide (org-element-contents tree))
      (when (plist-get info :talk-check)
        (org-element-put-property slide :talk-line (ox-talk-slides--line slide)))
      (let ((notes (ox-talk-slides--part slide "talk-notes")))
        (if (and (plist-get info :talk-notes) (org-element-contents notes))
            ;; Numbered apart, or a footnote to a note would be on the slide.
            (when-let* ((footnotes (ox-talk-slides--footnotes (list notes) definitions)))
              (org-element-adopt notes footnotes))
          (org-element-extract notes)))
      (when-let* ((footnotes (ox-talk-slides--footnotes
                              (list (ox-talk-slides--part slide "talk-title")
                                    (ox-talk-slides--part slide "talk-content"))
                              definitions)))
        (org-element-adopt slide footnotes))
      (org-element-map slide 'table #'ox-talk-add-header-rule))
    tree))

;;; Backend

(org-cite-register-processor 'talk-slides
  :export-citation #'ox-talk-cite-citation
  :export-bibliography (lambda (&rest _) "")
  :cite-styles '((("text" "t")) (("author" "a")) (("noauthor" "na"))
                 (("nocite" "n")) (("nil"))))

(org-export-define-derived-backend 'talk-slides 'html
  :filters-alist
  '((:filter-options . ox-talk-check-structure)
    (:filter-parse-tree . ox-talk-slides--prepare))
  :menu-entry
  '(?s "Export slides"
       ((?s "Without notes, to HTML file"
            (lambda (a s v _b) (ox-talk-slides-export-to-html a s v)))
        (?o "Without notes, and open"
            (lambda (a s v _b) (ox-talk-slides-export-and-open a s v)))
        (?n "With notes, to HTML file"
            (lambda (a s v _b) (ox-talk-slides-export-with-notes a s v)))
        (?p "Present: with notes, and open"
            (lambda (a s v _b) (ox-talk-slides-present a s v)))
        (?c "Check for slides with too much on them"
            (lambda (_a _s _v _b) (ox-talk-slides-check)))))
  :options-alist
  '((:subtitle "SUBTITLE" nil nil parse)
    (:logo "LOGO" nil ox-talk-logo t)
    (:slide-theme "SLIDE_THEME" nil ox-talk-slides-theme t)
    (:cite-export "CITE_EXPORT" nil '((t talk-slides)))
    (:html-doctype "HTML_DOCTYPE" nil "html5")
    (:html-indent nil nil nil)
    (:with-latex nil "tex" 'mathjax)
    (:with-smart-quotes nil "'" t))
  :translate-alist
  '((center-block . ox-talk-slides--element)
    (example-block . ox-talk-slides--element)
    (export-block . ox-talk-slides--export-block)
    (export-snippet . ox-talk-slides--export-snippet)
    (fixed-width . ox-talk-slides--element)
    (footnote-reference . ox-talk-slides--footnote-reference)
    (inner-template . ox-talk-slides--inner-template)
    (item . ox-talk-slides--item)
    (keyword . ox-talk-slides--keyword)
    (latex-environment . ox-talk-slides--element)
    (latex-fragment . ox-talk-slides--math)
    (link . ox-talk-slides--link)
    (paragraph . ox-talk-slides--element)
    (plain-list . ox-talk-slides--element)
    (quote-block . ox-talk-slides--element)
    (special-block . ox-talk-slides--element)
    (src-block . ox-talk-slides--element)
    (table . ox-talk-slides--element)
    (template . ox-talk-slides--template)
    (underline . ox-talk-slides--underline)
    (verse-block . ox-talk-slides--element)))

;;; Helpers

(defun ox-talk-slides--attribute (text)
  "Return TEXT escaped for use in an HTML attribute."
  (replace-regexp-in-string
   "[ \t\n]+" " " (string-replace "\"" "&quot;" (org-html-encode-plain-text text))))

(defun ox-talk-slides--css-value (value)
  "Return VALUE, an image option, if it is safe inside a style, or nil."
  (and value (string-match-p "\\`[-+.%#,() [:alnum:]]+\\'" value) value))

(defun ox-talk-slides--join (elements info)
  "Convert ELEMENTS one by one and join them; INFO is the export state."
  (string-join (ox-talk-slides--strings elements info) "\n"))

(defun ox-talk-slides--strings (elements info)
  "Convert each of ELEMENTS and return the strings that are not empty.
INFO is the export state."
  (delq nil (mapcar (lambda (e)
                      (org-string-nw-p (string-trim (or (org-export-data e info) ""))))
                    elements)))

(defun ox-talk-slides--title (objects info)
  "Convert OBJECTS, a title, or return nil if it is empty.
INFO is the export state."
  (org-string-nw-p
   (string-trim (org-export-data (ox-talk-curl-quotes objects) info))))

;;; Steps

(defun ox-talk-slides--step-p (element)
  "Non-nil if ELEMENT is to appear as one piece, by a key press."
  (ox-talk-yes-p
   (plist-get (org-export-read-attribute :attr_slides element) :step)))

(defun ox-talk-slides--steps-p (item)
  "Non-nil if the list ITEM is to appear by a key press.
The nearest list around it with \":steps\" decides, or else the slide."
  (let ((value
         (org-element-lineage-map item
             (lambda (e)
               (or (and (ox-talk-block-p e "talk-notes") "no") (plist-get (org-export-read-attribute :attr_slides e) :steps)
                   (when-let* ((slide (org-element-property :talk-slide e)))
                     (ox-talk-option slide "steps"))))
           '(plain-list special-block) nil t)))
    (ox-talk-yes-p value)))

(defun ox-talk-slides--add-step (html)
  "Mark the first tag in HTML as a step."
  (replace-regexp-in-string "\\`\\(<[a-z0-9]+\\)" "\\1 data-step" html))

;;; Elements

(defun ox-talk-slides--element (element contents info)
  "Convert ELEMENT with CONTENTS, and mark it if it is a step.
INFO is the export state."
  (let ((html
         (string-trim
          (pcase (org-element-type element)
            ('paragraph (ox-talk-slides--paragraph element contents info))
            ('plain-list (ox-talk-slides--list element contents))
            ('table (ox-talk-slides--table element info))
            ('latex-environment (ox-talk-slides--math element contents info))
            ('special-block (ox-talk-slides--special-block element contents info))
            ('quote-block (format "<blockquote>\n%s\n</blockquote>"
                                  (string-trim (or contents ""))))
            ('center-block (format "<div style=\"text-align: center\">\n%s\n</div>"
                                   (string-trim (or contents ""))))
            ('verse-block (org-html-verse-block element contents info))
            (_ (ox-talk-slides--code element))))))
    (if (and (ox-talk-slides--step-p element) (not (string-empty-p html)))
        (ox-talk-slides--add-step
         ;; A cell inside a slide without cells has no tag of its own.
         (if (string-prefix-p "<" html) html (format "<div>%s</div>" html)))
      html)))

(defun ox-talk-slides--code (element)
  "Convert ELEMENT, a source, example, or fixed-width block."
  (format "<pre><code>%s</code></pre>"
          (org-html-encode-plain-text
           (string-trim-right
            (if (eq (org-element-type element) 'fixed-width)
                (org-remove-indentation (org-element-property :value element))
              (car (org-export-unravel-code element)))))))

(defun ox-talk-slides--paragraph (paragraph contents info)
  "Convert PARAGRAPH with CONTENTS; INFO is the export state.
Images with no text beside them become figures."
  (let* ((contents (string-trim (or contents "")))
         (parent (org-element-parent paragraph))
         (part (org-element-property :talk-part paragraph))
         (pictures (seq-remove (lambda (o) (and (stringp o) (string-blank-p o)))
                               (org-element-contents paragraph))))
    (cond
     ((string-empty-p contents) "")
     ((and pictures (seq-every-p #'ox-talk-slides--picture-p pictures))
      (mapconcat (lambda (p) (ox-talk-slides--figure p paragraph info)) pictures "\n"))
     ((and (eq (org-element-type parent) 'item)
           (eq paragraph (car (org-element-contents parent))))
      contents)
     ((and (ox-talk-block-p parent "talk-footnote")
           (eq paragraph (car (org-element-contents parent))))
      contents)
     (t (format "<p%s>%s</p>"
                (if part (format " class=\"%s\"" part) "") contents)))))

(defun ox-talk-slides--list (list contents)
  "Convert the plain LIST with CONTENTS."
  (let ((tag (pcase (org-element-property :type list)
               ('ordered "ol") ('descriptive "dl") (_ "ul")))
        (boxes (seq-some (lambda (i) (org-element-property :checkbox i))
                         (org-element-contents list))))
    (format "<%s%s>\n%s\n</%s>" tag (if boxes " class=\"checkboxes\"" "")
            (string-trim (or contents "")) tag)))

(defun ox-talk-slides--item (item contents info)
  "Convert a list ITEM with CONTENTS; INFO is the export state."
  (let* ((type (org-element-property :type (org-element-parent item)))
         (step (if (ox-talk-slides--steps-p item) " data-step" ""))
         (counter (org-element-property :counter item))
         (box (pcase (org-element-property :checkbox item)
                ('on "☑") ('off "☐") ('trans "◪")))
         (box (if box (format "<span class=\"checkbox\">%s</span>" box) ""))
         (contents (string-trim (or contents "")))
         (tag (org-element-property :tag item)))
    (if (eq type 'descriptive)
        (format "<div%s><dt>%s%s</dt><dd>%s</dd></div>\n" step box
                (if tag (org-export-data tag info) "") contents)
      (format "<li%s%s>%s%s</li>\n" step
              (if (and counter (eq type 'ordered)) (format " value=\"%d\"" counter) "")
              box contents))))

(defun ox-talk-slides--table (table info)
  "Convert TABLE; INFO is the export state.
Its first row is a header, since a rule was added below it."
  (if (eq (org-element-property :type table) 'table.el)
      (format "<pre>%s</pre>" (org-html-encode-plain-text
                               (org-element-property :value table)))
    (let* ((skip (if (org-export-table-has-special-column-p table) 1 0))
           (header (org-export-table-has-header-p table info))
           (cookies (ox-talk-table-cookies table))
           (caption (org-export-get-caption table))
           head body)
      (dolist (row (org-element-contents table))
        (when (and (eq (org-element-property :type row) 'standard)
                   (not (org-export-table-row-is-special-p row info)))
          (let* ((headp (and header (= 1 (org-export-table-row-group row info))))
                 (tag (if headp "th" "td"))
                 (html
                  (format
                   "<tr>%s</tr>"
                   (cl-loop
                    for cell in (nthcdr skip (org-element-contents row))
                    for column from skip
                    for align = (pcase (cdr (assq column cookies))
                                  ("c" " style=\"text-align: center\"")
                                  ("r" " style=\"text-align: right\"")
                                  (_ ""))
                    concat (format "<%s%s>%s</%s>" tag align
                                   (org-export-data (org-element-contents cell) info)
                                   tag)))))
            (if headp (push html head) (push html body)))))
      (format "<table>\n%s%s<tbody>\n%s\n</tbody>\n</table>"
              (if caption
                  (format "<caption>%s</caption>\n" (org-export-data caption info)) "")
              (if head (format "<thead>\n%s\n</thead>\n"
                               (string-join (nreverse head) "\n")) "")
              (string-join (nreverse body) "\n")))))

(defun ox-talk-slides--math (element _contents _info)
  "Convert the math in ELEMENT for KaTeX."
  (pcase-let ((`(,display . ,latex) (ox-talk-math element)))
    (format "<span class=\"math%s\">%s</span>" (if display " display" "")
            (org-html-encode-plain-text latex))))

(defun ox-talk-slides--underline (_underline contents _info)
  "Convert underlined CONTENTS."
  (format "<u>%s</u>" (or contents "")))

(defun ox-talk-slides--footnote-reference (reference _contents _info)
  "Return the number of a footnote REFERENCE."
  (format "<sup>%s</sup>" (org-element-property :talk-number reference)))

(defun ox-talk-slides--export-block (block _contents _info)
  "Pass on a raw export BLOCK of HTML."
  (if (string= (org-element-property :type block) "HTML")
      (org-remove-indentation (org-element-property :value block))
    ""))

(defun ox-talk-slides--export-snippet (snippet _contents _info)
  "Pass on a raw export SNIPPET of HTML."
  (if (eq (org-export-snippet-backend snippet) 'html)
      (org-element-property :value snippet)
    ""))

(defun ox-talk-slides--keyword (keyword _contents _info)
  "Pass on a raw \"#+html:\" KEYWORD and drop all others."
  (if (string= (org-element-property :key keyword) "HTML")
      (org-element-property :value keyword)
    ""))

(defun ox-talk-slides--link (link desc info)
  "Convert LINK with description DESC; INFO is the export state.
Links to files and to other places in the lecture become plain text."
  (let ((type (org-element-property :type link))
        (path (org-element-property :path link))
        (desc (org-string-nw-p desc)))
    (cond
     ((ox-talk-image-p link) (ox-talk-slides--image link info))
     ((org-export-custom-protocol-maybe link desc 'html info))
     ((member type '("http" "https" "mailto"))
      (let ((url (concat type ":" path)))
        (format "<a href=\"%s\" target=\"_blank\" rel=\"noopener\">%s</a>"
                (ox-talk-slides--attribute url)
                (or desc (org-html-encode-plain-text url)))))
     (desc)
     (t (org-html-encode-plain-text
         (if (string= type "file") (file-name-nondirectory path)
           (string-trim-left path "[*#]+")))))))

;;; Images

(defun ox-talk-slides--picture-p (object)
  "Non-nil if OBJECT is an image, or a link around one."
  (and (eq (org-element-type object) 'link)
       (or (ox-talk-image-p object)
           (let ((contents (org-element-contents object)))
             (and contents (null (cdr contents))
                  (ox-talk-slides--picture-p (car contents)))))))

(defun ox-talk-slides--image-options (link)
  "Return the \"#+attr_presenter:\" options for the image LINK, a plist."
  (when-let* ((parent (org-element-lineage link 'paragraph)))
    (org-export-read-attribute :attr_presenter parent)))

(defun ox-talk-slides--background-p (paragraph)
  "Non-nil if PARAGRAPH is an image to put behind the slide or cell."
  (and (eq (org-element-type paragraph) 'paragraph)
       (ox-talk-yes-p (plist-get (org-export-read-attribute :attr_presenter paragraph)
                                 :background))))

(defun ox-talk-slides--image-layout-p (element)
  "Non-nil if ELEMENT is on a slide whose file asks for the Image layout.
Its image fills the slide, unless its own size says otherwise."
  (org-element-lineage-map element
      (lambda (e)
        (when-let* ((slide (org-element-property :talk-slide e)))
          (string= "image" (downcase (or (ox-talk-option slide "layout") "")))))
    'special-block nil t))

(defun ox-talk-slides--figure (picture paragraph info)
  "Convert PICTURE, a link in PARAGRAPH, to a figure; INFO is the state."
  (let* ((html (string-trim (org-export-data picture info)))
         (options (org-export-read-attribute :attr_presenter paragraph))
         (background (ox-talk-slides--background-p paragraph))
         (size (downcase (or (plist-get options :size) "")))
         (caption (org-export-get-caption paragraph))
         (parent (org-element-parent paragraph))
         (classes
          (delq nil
                (list (and background "background")
                      (cond ((member size '("cover" "contain")) size)
                            ((or background (ox-talk-slides--image-layout-p paragraph))
                             "cover")
                            (t "contain"))
                      (unless (seq-some (lambda (type) (ox-talk-block-p parent type))
                                        '("talk-content" "talk-logo" "cell"))
                        "small")
                      (and (plist-get options :class)
                           (ox-talk-slides--attribute (plist-get options :class)))))))
    (if (string-empty-p html) ""
      (format "<figure class=\"%s\">%s%s</figure>"
              (string-join classes " ") html
              (if (and caption (not background))
                  (format "<figcaption>%s</figcaption>" (org-export-data caption info))
                "")))))

(defun ox-talk-slides--image (link info)
  "Convert the image LINK; INFO is the export state.
The image itself is kept once, at the end of the page."
  (let ((id (ox-talk-slides--store link info)))
    (if (null id) ""
      (let* ((options (ox-talk-slides--image-options link))
             (paragraph (org-element-lineage link 'paragraph))
             (caption (and paragraph (org-export-get-caption paragraph)))
             (alt (or (plist-get options :alt)
                      (and caption (ox-talk-text caption)) ""))
             (x (ox-talk-slides--css-value (plist-get options :x)))
             (y (ox-talk-slides--css-value (plist-get options :y)))
             (opacity (ox-talk-slides--css-value (plist-get options :opacity)))
             (filter (plist-get options :filter))
             (filter (or (cdr (assoc filter ox-talk-slides--filters))
                         (ox-talk-slides--css-value filter)))
             (style (concat
                     (and (or x y)
                          (format "object-position: %s %s; "
                                  (or x "center") (or y "center")))
                     (and opacity (format "opacity: %s; " opacity))
                     (and filter (format "filter: %s; " filter))))
             (inline (not (and paragraph
                               (seq-every-p
                                (lambda (o) (or (and (stringp o) (string-blank-p o))
                                                (ox-talk-slides--picture-p o)))
                                (org-element-contents paragraph)))))
             (attributes
              (concat
               (format " class=\"picture%s\" data-image=\"%s\""
                       (if inline " inline" "") id)
               (and (plist-get options :title)
                    (format " title=\"%s\""
                            (ox-talk-slides--attribute (plist-get options :title))))
               (and (org-string-nw-p style)
                    (format " style=\"%s\"" (string-trim style))))))
        (if (ox-talk-slides--video-p (org-element-property :path link))
            (format "<video%s controls playsinline></video>" attributes)
          (format "<img%s alt=\"%s\">" attributes (ox-talk-slides--attribute alt)))))))

(defun ox-talk-slides--video-p (path)
  "Non-nil if PATH is the name of a video."
  (let ((case-fold-search t)) (string-match-p "\\.\\(?:mp4\\|mov\\|m4v\\)\\'" path)))

(defun ox-talk-slides--store (link info)
  "Keep the image of LINK in INFO and return its id, or nil if it is missing."
  (let* ((images (plist-get info :talk-images))
         (local (string= (org-element-property :type link) "file"))
         (path (org-element-property :path link))
         (name (if local (expand-file-name path)
                 (concat (org-element-property :type link) ":" path)))
         (known (assoc name (cdr images))))
    (if known (cadr known)
      (let* ((data (if local (ox-talk-slides--file-data name)
                     (ox-talk-slides--remote-data name)))
             (id (and data (format "i%d" (length images)))))
        (unless data (message "Slides: missing image left out: %s" path))
        (setcdr images (cons (list name id data) (cdr images)))
        id))))

(defun ox-talk-slides--data-address (file extension)
  "Return FILE as a data: address, by its EXTENSION."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (base64-encode-region (point-min) (point-max) t)
    (goto-char (point-min))
    (insert (format "data:%s;base64,"
                    (pcase (downcase extension)
                      ((or "jpg" "jpeg") "image/jpeg")
                      ("svg" "image/svg+xml")
                      ((or "tif" "tiff") "image/tiff")
                      ((or "mp4" "m4v") "video/mp4")
                      ("mov" "video/quicktime")
                      (other (concat "image/" other)))))
    (buffer-string)))

(defun ox-talk-slides--file-data (file)
  "Return the image FILE as a data: address, or nil if it cannot be read.
Large images are made smaller, and types that browsers do not all show
become JPEG."
  (when (and (file-readable-p file) (not (file-directory-p file)))
    (let* ((extension (downcase (or (file-name-extension file) "")))
           (convert (member extension '("heic" "tif" "tiff")))
           (scale (member extension '("jpg" "jpeg" "png")))
           (new-extension (if convert "jpg" extension))
           (copy (make-temp-file "slide" nil (concat "." new-extension))))
      (unwind-protect
          (if (and (or convert scale)
                   (ox-talk-slides--shrink file copy (and convert t))
                   (> (file-attribute-size (file-attributes copy)) 0))
              (ox-talk-slides--data-address copy new-extension)
            (ox-talk-slides--data-address file extension))
        (delete-file copy)))))

(defun ox-talk-slides--shrink (file copy convert)
  "Write a smaller version of the image FILE to COPY.
Return nil if none was made: FILE is small enough, or no program is there
to do it.  With CONVERT, write a JPEG whatever the size."
  (let ((limit ox-talk-slides-image-size))
    (cond
     ((executable-find "sips")
      (let ((longest
             (with-temp-buffer
               (call-process "sips" nil t nil "-g" "pixelWidth" "-g" "pixelHeight" file)
               (goto-char (point-min))
               (cl-loop while (re-search-forward "pixel[A-Za-z]+: \\([0-9]+\\)" nil t)
                        maximize (string-to-number (match-string 1))))))
        (when (and longest (or convert (> longest limit)))
          (eq 0 (apply #'call-process "sips" nil nil nil
                       (append (and convert '("-s" "format" "jpeg"))
                               (and (> longest limit)
                                    (list "-Z" (number-to-string limit)))
                               (list file "--out" copy)))))))
     ((executable-find "magick")
      (eq 0 (call-process "magick" nil nil nil file "-resize"
                          (format "%dx%d>" limit limit) copy))))))

(defun ox-talk-slides--remote-data (url)
  "Download the image at URL and return it as a data: address, or nil.
The slides must work without the internet."
  (let* ((name (car (url-path-and-query (url-generic-parse-url url))))
         (extension (or (file-name-extension (or name "")) "png"))
         (file (make-temp-file "slide" nil (concat "." extension))))
    (unwind-protect
        (condition-case problem
            (let ((url-show-status nil))
              (with-timeout (30 (error "No answer"))
                (url-copy-file url file t))
              (and (> (file-attribute-size (file-attributes file)) 0)
                   (ox-talk-slides--file-data file)))
          (error (message "Slides: could not download %s: %s" url
                          (error-message-string problem))
                 nil))
      (when (file-exists-p file) (delete-file file)))))

;;; Themes

(defun ox-talk-slides--own-themes ()
  "Return the names of the themes in `ox-talk-slides-theme-directory'."
  (and (file-directory-p ox-talk-slides-theme-directory)
       (mapcar #'file-name-sans-extension
               (directory-files ox-talk-slides-theme-directory nil "\\`[^.].*\\.css\\'"))))

(defun ox-talk-slides--theme-names ()
  "Return the names of every theme, the user's own first."
  (delete-dups (append (ox-talk-slides--own-themes)
                       (mapcar #'car ox-talk-slides--themes))))

(defun ox-talk-slides--theme-file (name)
  "Return the file of the theme NAME, or nil if there is none.
A theme of the user's own replaces a built-in one with the same name."
  (let ((file (if (string-suffix-p ".css" name t) (expand-file-name name)
                (expand-file-name (concat name ".css")
                                  ox-talk-slides-theme-directory))))
    (and (file-regular-p file) (file-readable-p file) file)))

(defun ox-talk-slides--theme-text (name)
  "Return the CSS of the theme NAME, as it was written.
Signal an error if there is no such theme."
  (if-let* ((file (ox-talk-slides--theme-file name)))
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8)) (insert-file-contents file))
        (buffer-string))
    (or (cdr (assoc name ox-talk-slides--themes))
        (user-error "No slide theme named \"%s\"; there are: %s" name
                    (string-join (ox-talk-slides--theme-names) ", ")))))

(defun ox-talk-slides--embed-files (css directory)
  "Return CSS with the images and fonts that it names inside it.
Their names are relative to DIRECTORY."
  (replace-regexp-in-string
   "url([ \t\n]*\\(?:\"\\([^\"]*\\)\"\\|'\\([^']*\\)'\\|\\([^\"')]*\\)\\))"
   (lambda (match)
     (save-match-data
       (let ((name (string-trim (or (match-string 1 match) (match-string 2 match)
                                    (match-string 3 match)))))
         (cond
          ((string-match-p "\\`\\(?:data:\\|#\\)" name) match)
          ((string-match-p "\\`\\(?:[a-z]+:\\|\\)//" name)
           (message "Slides: the theme needs the internet for %s" name)
           match)
          (t
           (let* ((file (expand-file-name (url-unhex-string name) directory))
                  (extension (downcase (or (file-name-extension file) "")))
                  (data (and (file-regular-p file) (file-readable-p file)
                             (if (member extension '("woff2" "woff" "ttf" "otf"))
                                 (string-replace
                                  "data:image/" "data:font/"
                                  (ox-talk-slides--data-address file extension))
                               (ox-talk-slides--file-data file)))))
             (unless data (message "Slides: missing file in the theme: %s" name))
             (format "url(%s)" (or data "data:,"))))))))
   css t t))

(defun ox-talk-slides--theme (info)
  "Return the CSS of the theme that INFO asks for.
The light theme comes before it, so that a theme need not set everything."
  (let* ((name (or (org-string-nw-p (plist-get info :slide-theme)) "light"))
         (name (string-trim name))
         (file (ox-talk-slides--theme-file name))
         (css (ox-talk-slides--theme-text name)))
    (when file
      (setq css (ox-talk-slides--embed-files css (file-name-directory file)))
      (when (string-match-p "@import" css)
        (message "Slides: \"@import\" in a theme does not work; copy the rules into it")))
    (concat (and (or file (not (string= name "light"))) ox-talk-slides-light-css)
            ;; Nothing in the theme may end the style element.
            (replace-regexp-in-string "</" "<\\\\/" css))))

;;; Slides

(defun ox-talk-slides--special-block (block contents info)
  "Convert BLOCK with CONTENTS; INFO is the export state."
  (pcase (org-element-property :type block)
    ("talk-slide" (ox-talk-slides--slide block info))
    ("talk-footnotes" (format "<div class=\"footnotes\">\n%s\n</div>"
                              (string-trim (or contents ""))))
    ("talk-footnote" (format "<p><sup>%d</sup> %s</p>\n"
                             (org-element-property :talk-number block)
                             (string-trim (or contents ""))))
    ("talk-notes"
     ;; Raw HTML in a note must not be able to end the template early.
     (format "<template class=\"notes\">\n%s\n</template>"
             (let ((case-fold-search t))
               (replace-regexp-in-string "</\\(template\\)" "&lt;/\\1"
                                         (string-trim (or contents ""))))))
    ("talk-logo" (if (org-string-nw-p contents)
                     (format "<div class=\"logo\">%s</div>" (string-trim contents)) ""))
    ((pred (lambda (_) (ox-talk-block-p block "cell")))
     (let ((heading (ox-talk-slides--title (ox-talk-cell-title block) info))
           (body (ox-talk-slides--join (org-element-contents block) info)))
       (string-trim (concat (and heading (format "<h3>%s</h3>\n" heading)) body))))
    (type (format "<div class=\"%s\">\n%s\n</div>" (ox-talk-slides--attribute type)
                  (string-trim (or contents ""))))))

(defun ox-talk-slides--layout (slide titlep cells lone-image)
  "Return the name of the layout of SLIDE, in lower case.
TITLEP is non-nil if it has a title.  CELLS is the number of its cells, or
nil if it is not divided.  LONE-IMAGE is non-nil if it is one image and
nothing else.  A layout named in the file is used if it exists."
  (let ((name (ox-talk-option slide "layout")))
    (cond
     ((and (org-string-nw-p name) (member-ignore-case name ox-talk-layouts))
      (downcase name))
     ((eq (plist-get slide :kind) 'title) "cover")
     ((memq (plist-get slide :kind) '(section subsection)) "section")
     (lone-image "image")
     ((or (null cells) (< cells 1)) "default")
     (titlep "title-and-columns")
     ((= cells 1) "default")
     ((= cells 2) "split")
     ((= cells 3) "columns")
     (t "grid"))))

(defun ox-talk-slides--cell (element html)
  "Return HTML, made from ELEMENT, as a cell."
  (if (and (ox-talk-block-p element "cell") (ox-talk-slides--step-p element))
      ;; The mark belongs to the whole cell, not to the first thing in it.
      (format "<div class=\"cell\" data-step>\n%s\n</div>"
              (replace-regexp-in-string "\\`\\(<[a-z0-9]+\\) data-step" "\\1" html))
    (format "<div class=\"cell\">\n%s\n</div>" html)))

(defun ox-talk-slides--slide (block info)
  "Convert the \"talk-slide\" BLOCK; INFO is the export state."
  (pcase-let*
      ((slide (org-element-property :talk-slide block))
       (title (ox-talk-slides--part block "talk-title"))
       (content (ox-talk-slides--part block "talk-content"))
       (after (delq nil (list (ox-talk-slides--part block "talk-footnotes")
                              (ox-talk-slides--part block "talk-notes"))))
       (kind (plist-get slide :kind))
       (title (ox-talk-slides--title
               (org-element-contents (car (org-element-contents title))) info))
       (tag (if (memq kind '(title section)) "h1" "h2"))
       (heading (and title (format "<%s>%s</%s>" tag title tag)))
       (backgrounds (seq-filter #'ox-talk-slides--background-p
                                (org-element-contents content)))
       ;; Pairs of an element and its HTML, for whatever shows something.
       (parts (delq nil
                    (mapcar (lambda (e)
                              (when-let* ((html (car (ox-talk-slides--strings
                                                      (list e) info))))
                                (cons e html)))
                            (seq-difference (org-element-contents content)
                                            backgrounds #'eq))))
       (cells (and (ox-talk-yes-p (ox-talk-option slide "cells")) (length parts)))
       (layout (ox-talk-slides--layout
                slide title cells
                (and (null title) (null (cdr parts)) parts
                     (string-match-p "\\`<figure[^>]*>\\(?:.\\|\n\\)*</figure>\\'"
                                     (cdar parts)))))
       (body
        (cond
         ((eq kind 'title)
          (let ((logo (seq-filter (lambda (p) (ox-talk-block-p (car p) "talk-logo"))
                                  parts)))
            (concat "<div class=\"text\">\n"
                    (string-join (cons heading (mapcar #'cdr (seq-difference parts logo)))
                                 "\n")
                    "\n</div>\n" (mapconcat #'cdr logo "\n"))))
         ((member layout ox-talk-slides--cell-layouts)
          (let* ((beside (string= layout "title-and-columns"))
                 (columns
                  (if cells
                      (mapcar (lambda (p) (ox-talk-slides--cell (car p) (cdr p))) parts)
                    (and parts
                         (list (ox-talk-slides--cell
                                nil (mapconcat #'cdr parts "\n"))))))
                 ;; Without a place of its own, the title is a cell too.
                 (columns (if (and heading (not beside))
                              (cons (ox-talk-slides--cell nil heading) columns)
                            columns)))
            (setq cells (length columns))
            (concat (and beside heading (concat heading "\n"))
                    (format "<div class=\"cells\">\n%s\n</div>"
                            (string-join columns "\n")))))
         (t (setq cells nil)
            (string-join (delq nil (cons heading (mapcar #'cdr parts))) "\n")))))
    (format "<section class=\"slide\"%s data-kind=\"%s\" data-layout=\"%s\"%s>\n%s\n</section>\n"
            (if-let* ((line (org-element-property :talk-line block)))
                (format " data-line=\"%d\"" line) "")
            kind layout
            (if (member layout ox-talk-slides--cell-layouts)
                (format " data-cells=\"%d\"" cells) "")
            (string-join
             (delq nil
                   (append (ox-talk-slides--strings backgrounds info)
                           (list (org-string-nw-p body))
                           (ox-talk-slides--strings after info)))
             "\n"))))

(defun ox-talk-slides--inner-template (contents _info)
  "Return CONTENTS, the slides, unchanged."
  contents)

(defun ox-talk-slides--template (contents info)
  "Return the whole page around CONTENTS; INFO is the export state."
  (let ((math (string-search "class=\"math" contents))
        (images (cdr (plist-get info :talk-images)))
        (notes (plist-get info :talk-notes))
        (theme (ox-talk-slides--theme info)))
    (concat
     "<!DOCTYPE html>\n"
     (and notes "<!-- PRIVATE: this file contains speaker notes. Do not post it. -->\n")
     (format "<html lang=\"%s\">\n<head>\n" (or (plist-get info :language) "en"))
     "<meta charset=\"utf-8\">\n"
     "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
     (format "<title>%s%s</title>\n"
             (org-html-encode-plain-text
              (ox-talk-text (or (plist-get info :title) "Slides")))
             (if notes " (with notes)" ""))
     "<style>\n" ox-talk-slides-structure-css "</style>\n"
     (and math (concat "<style>" ox-talk-slides-katex-css "</style>\n"))
     "<style>\n" ox-talk-slides-base-css "</style>\n"
     "<style id=\"theme\">\n" theme "</style>\n"
     (and notes (concat "<style>\n" ox-talk-slides-presenter-css "</style>\n"))
     "</head>\n"
     ;; Lets the presenter window see that the slides were exported again.
     (if notes (format "<body data-build=\"%s\">\n" (md5 (concat theme contents) nil nil 'utf-8))
       "<body>\n")
     "<main id=\"deck\">\n"
     contents
     "</main>\n"
     "<script type=\"application/json\" id=\"talk-images\">"
     (json-encode (or (cl-loop for (_ id data) in (reverse images)
                               when id collect (cons id data))
                      (make-hash-table)))
     "</script>\n"
     (and math (concat "<script>" ox-talk-slides-katex-script "</script>\n"))
     "<script>\n" ox-talk-slides-script "</script>\n"
     (and notes (concat "<script>\n" ox-talk-slides-presenter-script "</script>\n"))
     (and (plist-get info :talk-check)
          (concat "<script>\n" ox-talk-slides-check-script "</script>\n"))
     "</body>\n</html>\n")))

;;; Linter

(defun ox-talk-slides--element-warnings (element)
  "Return a list of warnings about ELEMENT."
  (let ((raw (pcase (org-element-type element)
               ('keyword (org-element-property :key element))
               ('export-block (org-element-property :type element))
               ('export-snippet (upcase (org-element-property :back-end element))))))
    (append
     (and (member raw '("IA-PRESENTER" "MD" "MARKDOWN"))
          (ox-talk-block-above element)
          (list "Raw iA Presenter markup is left out of HTML slides"))
     (ox-talk-element-warnings element))))

(defun ox-talk-slides-lint-buffer ()
  "Return the problems in the current Org buffer.
The value is as in `ox-talk-lint-buffer'."
  (ox-talk-lint-buffer #'ox-talk-slides--element-warnings))

(defun ox-talk-slides--lint-before-export ()
  "Show any problems.  Signal an error if one of them must stop the export."
  (when-let* ((problems (ox-talk-slides-lint-buffer)))
    (ox-talk-show-problems problems "*Slides lint*")
    (ox-talk-stop-on-errors problems)))

;;; Finding slides with too much on them

(defun ox-talk-slides--chrome ()
  "Return the program to measure slides with, or signal an error."
  (or (if ox-talk-slides-chrome
          (executable-find (expand-file-name ox-talk-slides-chrome))
        (or (seq-find
             #'file-executable-p
             (mapcar (lambda (name)
                       (format "/Applications/%s.app/Contents/MacOS/%s" name name))
                     '("Google Chrome" "Chromium" "Brave Browser" "Microsoft Edge")))
            (seq-some #'executable-find
                      '("google-chrome" "google-chrome-stable" "chromium"
                        "chromium-browser"))))
      (user-error "Checking needs Google Chrome; see `ox-talk-slides-chrome'")))

(defun ox-talk-slides--measure (file)
  "Open the page FILE in a hidden browser, and return its report, an alist."
  (let* ((chrome (ox-talk-slides--chrome))
         (profile (make-temp-file "slides-chrome" t))
         (deadline (+ (float-time) 60))
         process)
    (unwind-protect
        (with-temp-buffer
          (setq process
                (make-process
                 :name "slides-check" :buffer (current-buffer) :noquery t
                 :connection-type 'pipe :coding 'utf-8
                 :stderr (get-buffer-create " *slides-check errors*")
                 :sentinel #'ignore
                 :command
                 (list chrome "--headless" "--disable-gpu" "--no-first-run"
                       "--disable-extensions" "--disable-background-networking"
                       (concat "--user-data-dir=" profile)
                       "--window-size=1920,1080" "--virtual-time-budget=20000"
                       "--dump-dom" (concat "file://" (url-hexify-string file url-path-allowed-chars)))))
          (while (and (process-live-p process) (< (float-time) deadline)
                      (not (save-excursion (goto-char (point-min))
                                           (search-forward "</html>" nil t))))
            (accept-process-output process 0.2))
          (accept-process-output process 0.1)
          (goto-char (point-min))
          (unless (re-search-forward "<pre id=\"talk-report\">\\([^<]*\\)</pre>" nil t)
            (user-error "Chrome did not measure the slides"))
          (let ((report (json-parse-string
                         (decode-coding-string (url-unhex-string (match-string 1)) 'utf-8)
                         :object-type 'alist :array-type 'list)))
            (when-let* ((problem (alist-get 'error report)))
              (user-error "Chrome could not measure the slides: %s" problem))
            report))
      (when (process-live-p process) (delete-process process))
      (when-let* ((buffer (get-buffer " *slides-check errors*")))
        (when-let* ((other (get-buffer-process buffer))) (delete-process other))
        (kill-buffer buffer))
      (ignore-errors (delete-directory profile t)))))

(defun ox-talk-slides--check-buffer ()
  "Measure the slides of the current buffer.
Return (COUNT FULL . PROBLEMS): the number of slides, how many of them have
too much on them, and a list as in `ox-talk-lint-buffer'."
  (let* ((file (make-temp-file "slides-check" nil ".html"))
         (org-export-before-processing-functions
          (cons #'ox-talk-slides--mark-lines org-export-before-processing-functions))
         (html (org-export-as 'talk-slides nil nil nil '(:talk-check t))))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region html nil file nil 'silent))
          (let ((report (ox-talk-slides--measure file)))
            (cl-list*
             (alist-get 'count report)
             (length (alist-get 'slides report))
             (cl-loop
              for slide in (alist-get 'slides report)
              nconc (mapcar
                     (lambda (problem)
                       (list (alist-get 'line slide) 'warning
                             (format "Slide %d (%s) %s" (alist-get 'slide slide)
                                     (alist-get 'title slide) problem)))
                     (alist-get 'problems slide))))))
      (delete-file file))))

;;; Commands

;;;###autoload
(defun ox-talk-slides-check ()
  "List the slides that have too much on them, with links to their lines.
Every slide is laid out in a hidden Chrome, in the lecture's theme, and
measured with all its steps showing.  Other problems in the file are
listed too.  Return the list, as in `ox-talk-lint-buffer'."
  (interactive)
  (let ((problems (ox-talk-slides-lint-buffer)))
    (when (seq-some (lambda (p) (eq (nth 1 p) 'error)) problems)
      (ox-talk-show-problems problems "*Slides check*")
      (ox-talk-stop-on-errors problems))
    (message "Measuring the slides...")
    (pcase-let* ((`(,count ,full . ,overfull)
                  (org-with-wide-buffer (ox-talk-slides--check-buffer)))
                 (problems (sort (append problems overfull)
                                 (lambda (a b) (< (car a) (car b))))))
      (if problems (ox-talk-show-problems problems "*Slides check*")
        (when-let* ((window (get-buffer-window "*Slides check*")))
          (quit-window nil window)))
      (if (zerop full) (message "All %d slides fit" count)
        (message "%d of %d slides have too much on them" full count))
      problems)))

;;;###autoload
(defun ox-talk-slides-copy-theme (theme name)
  "Copy THEME to a new theme called NAME, and open it to edit.
The new file goes into `ox-talk-slides-theme-directory'.  To use it, put
\"#+slide_theme: NAME\" in a lecture, or set `ox-talk-slides-theme'."
  (interactive
   (list (completing-read "Copy theme: " (ox-talk-slides--theme-names) nil t nil nil "light")
         (read-string "Name of the new theme: ")))
  (setq name (string-remove-suffix ".css" (string-trim name)))
  (unless (string-match-p "\\`[[:alnum:]][-_[:alnum:]]*\\'" name)
    (user-error "Use only letters, numbers, and hyphens in the name"))
  (let ((text (ox-talk-slides--theme-text theme))
        (file (expand-file-name (concat name ".css") ox-talk-slides-theme-directory)))
    (when (file-exists-p file)
      (user-error "There is already a theme named \"%s\"" name))
    (make-directory ox-talk-slides-theme-directory t)
    (let ((coding-system-for-write 'utf-8-unix))
      (write-region text nil file nil nil nil 'excl))
    (if noninteractive file
      (find-file file)
      (message "Use it with \"#+slide_theme: %s\"" name)
      file)))

(defun ox-talk-slides--export (suffix notes async subtreep visible-only)
  "Export to an HTML file whose name ends in SUFFIX, and return its name.
NOTES is non-nil to include the speaker notes.  ASYNC, SUBTREEP, and
VISIBLE-ONLY are as in `org-export-to-file'."
  (ox-talk-slides--lint-before-export)
  (let* ((org-export-coding-system 'utf-8-unix)
         (name (org-export-output-file-name ".html" subtreep))
         (file (concat (file-name-sans-extension name) suffix ".html")))
    (org-export-to-file 'talk-slides file async subtreep visible-only nil
                        (and notes '(:talk-notes t)))))

;;;###autoload
(defun ox-talk-slides-export-to-html (&optional async subtreep visible-only)
  "Export the current lecture's slides to an HTML file, without notes.
ASYNC, SUBTREEP, and VISIBLE-ONLY are as in `org-export-to-file'.  Return
the file's name."
  (interactive)
  (ox-talk-slides--export ox-talk-slides-suffix nil async subtreep visible-only))

;;;###autoload
(defun ox-talk-slides-export-with-notes (&optional async subtreep visible-only)
  "Export the current lecture's slides and speaker notes to an HTML file.
Do not post this file: anyone can read the notes in it.  The arguments are
as in `ox-talk-slides-export-to-html'."
  (interactive)
  (when (string= ox-talk-slides-suffix ox-talk-slides-presenter-suffix)
    (user-error "The files with and without notes have the same name"))
  (ox-talk-slides--export ox-talk-slides-presenter-suffix t
                          async subtreep visible-only))

;;;###autoload
(defun ox-talk-slides-present (&optional async subtreep visible-only)
  "Export the current lecture's slides with notes, and open them.
Press \"S\" in the browser for the window with the notes.  The arguments
are as in `ox-talk-slides-export-to-html'."
  (interactive)
  (let ((file (ox-talk-slides-export-with-notes async subtreep visible-only)))
    (unless async (browse-url-of-file (expand-file-name file)))
    file))

;;;###autoload
(defun ox-talk-slides-export-and-open (&optional async subtreep visible-only)
  "Export the current lecture's slides and open them in the browser.
The arguments are as in `ox-talk-slides-export-to-html'."
  (interactive)
  (let ((file (ox-talk-slides-export-to-html async subtreep visible-only)))
    (unless async (browse-url-of-file (expand-file-name file)))
    file))

(provide 'ox-talk-slides)
;;; ox-talk-slides.el ends here
