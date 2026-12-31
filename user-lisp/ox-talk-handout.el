;;; ox-talk-handout.el --- Export Org lectures as handouts -*- lexical-binding: t; -*-

;; Author: Randy Ridenour
;; Package-Requires: ((emacs "29.1") (org "9.7"))
;; Keywords: outlines, text

;;; Commentary:

;; Makes a printed handout from the same Org file that `ox-ia-presenter'
;; turns into a presentation.  The handout has the headlines, the text
;; outside blocks, and the slides, each in a box.  Speaker notes are removed
;; before anything is converted.
;;
;; The conversion to Typst is done by `ox-rlr-typst'.  This file prepares the
;; document, adds a page design, and handles slides, images, and citations.
;;
;; The HTML handout follows the same rules.  It can be a web page, or a
;; fragment for Canvas, which allows only some HTML: no style sheets, no
;; scripts, and no images kept on this computer.
;;
;; The slides can be boxed, plain, or left out: see `ox-talk-handout-slides'.
;; A single slide can differ: "#+begin_slide The answer :handout no".
;;
;; Images are left out, unless "#+attr_handout: :image yes" is above one or
;; `ox-talk-handout-images' is set.

;;; Code:

(require 'cl-lib)
(require 'oc)
(require 'oc-basic)
(require 'ox)
(require 'ox-html)
(require 'ox-ia-presenter)
(require 'ox-rlr-typst)
(require 'ox-talk-core)

(defgroup ox-talk-handout nil
  "Export Org lectures as handouts."
  :tag "Org Export Handout"
  :group 'org-export)

(defcustom ox-talk-handout-slides "boxed"
  "How slides appear in a handout.
A line \"#+handout_slides:\" overrides this for one file, and the option
\":handout\" on a \"#+begin_slide\" line overrides both for one slide."
  :type '(choice (const :tag "In a box" "boxed")
                 (const :tag "As ordinary text" "plain")
                 (const :tag "Left out" "no")))

(defcustom ox-talk-handout-images nil
  "Non-nil means a handout includes every image.
Otherwise it includes only those with a line \"#+attr_handout: :image yes\"
above them.  A line \"#+handout_images: yes\" or \"no\" overrides this for one
file, and the line above an image overrides both."
  :type 'boolean)

(defcustom ox-talk-handout-bibliography-style "chicago-author-date"
  "Typst citation style, or the absolute name of a CSL file."
  :type 'string)

(defcustom ox-talk-handout-suffix "-handout"
  "Text added to the Org file's name to make the handout's name."
  :type 'string)

(defcustom ox-talk-handout-typst-template "\
#let handout-image-height = 2.5in

#set page(paper: \"us-letter\", margin: 1in, numbering: \"1\")
#set text(font: \"Libertinus Serif\", size: 11pt)
#set par(justify: true, leading: 0.65em)
#set list(indent: 1em, body-indent: 0.5em)
#set enum(indent: 1em, body-indent: 0.5em)
#show heading: set block(above: 1.6em, below: 0.9em)
#show math.equation: set text(font: \"Libertinus Math\")
#show link: set text(fill: rgb(\"#1a4b8c\"))

#let handout-title(title: none, subtitle: none, author: none, institute: none, date: none) = {
  set align(center)
  set par(justify: false)
  if title != none { block(below: 0.8em, text(size: 1.5em, weight: \"bold\", title)) }
  if subtitle != none { block(below: 1.1em, text(size: 1.15em, subtitle)) }
  if author != none { block(below: 0.65em, author) }
  for item in (institute, date) {
    if item != none { block(below: 0.65em, text(size: 0.9em, fill: luma(60), item)) }
  }
  block(above: 1.2em, below: 1.5em, line(length: 100%, stroke: 0.5pt))
}

// A slide in a box.  It stays on one page unless it is very long.
#let handout-slide(title: none, body) = layout(size => {
  let content = {
    set par(justify: false)
    if title != none {
      block(below: 0.6em, strong(title))
      block(above: 0.6em, below: 0.9em, line(length: 100%, stroke: 0.3pt + luma(180)))
    }
    body
  }
  let box = block.with(
    width: 100%, above: 1.2em, below: 1.2em,
    inset: (x: 1em, y: 0.8em), radius: 2pt, stroke: 0.5pt + luma(150),
  )
  let height = measure(width: size.width, box(content)).height
  box(breakable: height > 8.5in, content)
})

// A slide's columns, side by side.
#let handout-cells(..cells) = {
  let count = cells.pos().len()
  grid(
    columns: (1fr,) * if count == 4 { 2 } else { calc.min(count, 3) },
    gutter: 1em,
    ..cells,
  )
}

// An image no larger than its natural size, the text width, or the limit.
#let handout-image(path, ..options) = align(center, if options.named().len() > 0 {
  image(path, ..options)
} else {
  layout(size => {
    let natural = measure(image(path))
    image(path, width: calc.min(
      size.width, natural.width,
      handout-image-height * (natural.width / natural.height),
    ))
  })
})
"
  "Typst code placed at the start of every PDF handout.
It must define handout-title, handout-slide, handout-cells, and
handout-image.  To change a detail in one lecture, use \"#+typst:\" lines instead."
  :type 'string)

(defcustom ox-talk-handout-html-css "\
body { max-width: 42em; margin: 2em auto; padding: 0 1em;
  font-family: Georgia, \"Libertinus Serif\", serif; line-height: 1.5; color: #222; }
header { text-align: center; border-bottom: 1px solid #444; margin-bottom: 2em; padding-bottom: 1em; }
header h1 { margin-bottom: 0.2em; }
header p { margin: 0.2em 0; }
header .subtitle { font-size: 1.2em; }
h2, h3, h4, h5 { line-height: 1.25; margin: 1.6em 0 0.6em; }
a { color: #1a4b8c; }
pre { overflow-x: auto; background: #f6f6f6; padding: 0.6em 0.8em; }
.footpara { display: inline; }
@media print { .slide { break-inside: avoid; } }
"
  "Style sheet of an HTML handout.
Canvas ignores style sheets, so the look of the slides and tables is in
`ox-talk-handout-html-styles' instead."
  :type 'string)

(defcustom ox-talk-handout-html-styles
  '((slide . "border: 1px solid #aaa; border-radius: 4px; padding: 0.8em 1em 0.2em; margin: 1.2em 0;")
    (title . "margin: 0 0 0.7em 0; padding-bottom: 0.4em; border-bottom: 1px solid #ccc;")
    (cells . "display: flex; flex-wrap: wrap; gap: 1em;")
    (cell . "flex: 1 1 %d%%; min-width: 9em;")
    (figure . "text-align: center;")
    (image . "max-width: 100%; max-height: 22em; width: auto; height: auto;")
    (table . "border-collapse: collapse; margin: 0.8em 0;")
    (header-cell . "padding: 0.2em 0.8em; border-bottom: 1px solid #444;")
    (data-cell . "padding: 0.2em 0.8em;")
    (missing . "border: 1px dashed #b00; padding: 0.5em 1em; display: inline-block;"))
  "Styles written on each part of an HTML handout, as (PART . CSS).
Canvas removes properties it does not know, font-weight among them.  The
%d in `cell' is the column's width."
  :type '(alist :key-type symbol :value-type string))

;;; Preparing the document, for any output format

(defun ox-talk-handout--check-structure (info _backend)
  "Stop the export if speaker notes might be printed or slides lost.
Return INFO."
  (let ((problems (ox-talk-structure-problems))
        (case-fold-search t))
    (pcase-dolist (`(,line ,_ ,text) (ox-talk-institute-warnings))
      (message "Handout: line %d: %s" line text))
    (org-with-wide-buffer
     (goto-char (point-min))
     (while (re-search-forward "^[ \t]*#\\+begin_\\(notes\\|slides\\)\\_>" nil t)
       (let ((name (match-string-no-properties 1)))
         (when (eq (org-element-type (save-match-data (org-element-at-point)))
                   'special-block)
           (push (cons (line-number-at-pos)
                       (format "Unknown block %s; write #+begin_%s"
                               name (substring name 0 -1)))
                 problems)))))
    (when problems
      (user-error "Export stopped (lines counted after includes):\n%s"
                  (mapconcat (lambda (p) (format "line %d: %s" (car p) (cdr p)))
                             (sort problems (lambda (a b) (< (car a) (car b))))
                             "\n"))))
  info)

(defun ox-talk-handout--style (value source)
  "Return VALUE, a way to show slides, as \"boxed\", \"plain\", or \"no\".
SOURCE says where it came from, for the error message."
  (pcase (downcase (string-trim (format "%s" value)))
    ((or "boxed" "box" "yes" "t") "boxed")
    ("plain" "plain")
    ((or "no" "none" "nil") "no")
    (_ (user-error "%s should be boxed, plain, or no; not %s" source value))))

(defun ox-talk-handout--yes-p (value source)
  "Non-nil if VALUE means yes; nil if it means no.
SOURCE says where it came from, for the error message."
  (pcase (downcase (string-trim (format "%s" value)))
    ((or "yes" "t" "true") t)
    ((or "no" "nil" "false") nil)
    (_ (user-error "%s should be yes or no, not %s" source value))))

(defun ox-talk-handout--include-image-p (image default)
  "Non-nil if the handout should have IMAGE, a link.
The nearest \"#+attr_handout:\" line around it decides, or else DEFAULT."
  (let* ((holder (org-element-lineage-map image
                     (lambda (e) (and (org-element-property :attr_handout e) e))
                   nil nil t))
         (options (and holder
                       (org-export-read-attribute :attr_handout holder))))
    (cl-loop for (key) on options by #'cddr
             unless (eq key :image)
             do (user-error "Unknown option %s on an attr_handout line; use :image yes"
                            key))
    (if (plist-member options :image)
        ;; A bare ":image" reads as nil, but was surely meant as a yes.
        (ox-talk-handout--yes-p (or (plist-get options :image) "yes")
                                "attr_handout :image")
      default)))

(defun ox-talk-handout--remove-images (tree default)
  "Remove from TREE the images that the handout should not have.
Whatever held only an image goes too, except headlines.  DEFAULT is non-nil
to keep images that have no \"#+attr_handout:\" line."
  (dolist (image (org-element-map tree 'link
                   (lambda (l)
                     (and (not (org-element-contents l))
                          (org-export-inline-image-p l org-html-inline-image-rules)
                          (not (ox-talk-handout--include-image-p l default))
                          l))))
    (let ((element image) parent)
      (while element
        (setq parent (org-element-parent element))
        (org-element-extract element)
        (setq element
              (and (memq (org-element-type parent)
                         '(bold italic underline link paragraph item plain-list
                                center-block quote-block special-block))
                   (not (seq-some (lambda (c) (or (not (stringp c)) (org-string-nw-p c)))
                                  (org-element-contents parent)))
                   parent))))))

(defun ox-talk-handout--prepare (tree _backend info)
  "Remove the notes from TREE and prepare its slide blocks.
Images are removed too, unless they are asked for.
Each slide block gets the properties :talk-style, :talk-cells if it has
columns, and :talk-title unless it only repeats the headline above it.
INFO is the export state."
  (let ((default (ox-talk-handout--style (plist-get info :handout-slides)
                                         "handout_slides"))
        (find (lambda (type)
                (org-element-map tree 'special-block
                  (lambda (b) (and (ox-talk-block-p b type) b))))))
    (mapc #'org-element-extract (funcall find "note"))
    ;; Makes an image used as a link's text into a link object of its own.
    (org-export-insert-image-links tree info org-html-inline-image-rules)
    (ox-talk-handout--remove-images
     tree (ox-talk-handout--yes-p (plist-get info :handout-images-default)
                                  "handout_images"))
    (dolist (slide (funcall find "slide"))
      (let* ((parsed (ox-talk-parse-slide-line
                      (org-element-property :parameters slide)))
             (option (cdr (assoc "handout" (cdr parsed))))
             (style (if option (ox-talk-handout--style option ":handout") default))
             (title (and (car parsed)
                         (org-element-parse-secondary-string
                          (car parsed) (org-element-restriction 'headline) slide)))
             (headline (org-element-lineage slide 'headline)))
        (when (and title headline
                   (string= (ox-talk-text title)
                            (ox-talk-text
                             (org-element-property :title headline))))
          (setq title nil))
        (if (or (string= style "no")
                (not (or title (org-element-contents slide))))
            (org-element-extract slide)
          (org-element-put-property slide :talk-style style)
          (org-element-put-property slide :talk-title title)
          (org-element-put-property
           slide :talk-cells
           (and (member (cdr (assoc "cells" (cdr parsed))) '("yes" "t" "true"))
                (cdr (org-element-contents slide))
                t))
          (org-element-map slide 'table #'ox-talk-add-header-rule)))))
  tree)

(defun ox-talk-handout--output-name (extension subtreep)
  "Return the handout's file name, ending in EXTENSION.
SUBTREEP is as in `org-export-output-file-name'."
  (let ((name (org-export-output-file-name extension subtreep)))
    (concat (file-name-sans-extension name) ox-talk-handout-suffix extension)))

;;; Citations

(defun ox-talk-handout--bib-entries (keys files)
  "Return the entries for KEYS in the BibTeX FILES.
The value is an alist of (KEY . TEXT).  Abbreviations defined with @string
have the key nil."
  (let ((case-fold-search t) entries)
    (dolist (file files)
      (when (file-readable-p file)
        (with-temp-buffer
          (insert-file-contents file)
          (with-syntax-table (let ((table (make-syntax-table)))
                               (modify-syntax-entry ?\{ "(}" table)
                               (modify-syntax-entry ?\} "){" table)
                               (dolist (c '(?\( ?\) ?\[ ?\] ?\") table)
                                 (modify-syntax-entry c "." table)))
            (while (re-search-forward
                    "^[ \t]*@\\([a-z]+\\)[ \t]*{[ \t\n]*\\([^ \t\n,}=]*\\)" nil t)
              (let ((type (downcase (match-string 1)))
                    (key (match-string 2))
                    (start (match-beginning 0)))
                (goto-char (match-end 1))
                (skip-chars-forward " \t")
                (when (ignore-errors (forward-sexp) t)
                  (let ((text (buffer-substring-no-properties start (point))))
                    (cond
                     ((string= type "string") (push (cons nil text) entries))
                     ((and (member key keys) (not (assoc key entries)))
                      (push (cons key text) entries)))))))))))
    (nreverse entries)))

(defun ox-talk-handout--manual-bibliography-p (info)
  "Non-nil if the document in INFO has its own Typst bibliography call."
  (org-element-map (plist-get info :parse-tree) '(keyword export-block)
    (lambda (e)
      (and (member (or (org-element-property :key e) (org-element-property :type e))
                   '("TYPST" "TYP"))
           (string-match-p "#bibliography(" (org-element-property :value e))))
    info t))

(defun ox-talk-handout--entries (info)
  "Return the bibliography entries cited in the document in INFO.
See `ox-talk-handout--bib-entries'."
  (if (plist-member info :talk-entries)
      (plist-get info :talk-entries)
    (let ((entries (ox-talk-handout--bib-entries
                    (org-element-map (plist-get info :parse-tree) 'citation-reference
                      (lambda (r) (org-element-property :key r)) info)
                    (or (plist-get info :bibliography)
                        (org-cite-list-bibliography-files)))))
      (plist-put info :talk-entries entries)
      entries)))

(defun ox-talk-handout--typst-citation-reference (reference contents info)
  "Convert a citation REFERENCE with CONTENTS; INFO is the export state.
A key that is in no bibliography is shown, since Typst would stop there."
  (let ((key (org-element-property :key reference)))
    (if (or (ox-talk-handout--manual-bibliography-p info)
            (assoc key (ox-talk-handout--entries info)))
        ;; The short form <key> does not allow every key, such as ":2010aa".
        (string-replace
         (format "#cite(<%s>" key)
         (format "#cite(label(%s)" (ox-talk-handout--typst-string key))
         (org-rlr-typst-citation-reference reference contents info))
      (message "Handout: citation key not found: %s" key)
      (format "*(%s?)*" (org-rlr-typst-plain-text key nil)))))

(defun ox-talk-handout--typst-bibliography (info)
  "Return a Typst bibliography call for the document in INFO, or nil."
  (let ((entries (ox-talk-handout--entries info)))
    (when (and (seq-some #'car entries)
               (not (ox-talk-handout--manual-bibliography-p info)))
      (format "#bibliography(bytes(%s), style: %s)\n"
              (ox-talk-handout--typst-string (mapconcat #'cdr entries "\n\n"))
              (ox-talk-handout--typst-string ox-talk-handout-bibliography-style)))))

(defun ox-talk-handout--print-bibliography-p (info)
  "Non-nil if the document in INFO has a \"#+print_bibliography:\" line."
  (org-element-map (plist-get info :parse-tree) 'keyword
    (lambda (k) (string= (org-element-property :key k) "PRINT_BIBLIOGRAPHY"))
    info t))

;;; Typst

(org-export-define-derived-backend 'talk-handout-typst 'rlr-typst
  :filters-alist
  '((:filter-options . ox-talk-handout--check-structure)
    (:filter-parse-tree . ox-talk-handout--prepare))
  :menu-entry
  '(?H "Export handout"
       ((?h "To HTML file"
            (lambda (a s v _b) (ox-talk-handout-export-to-html a s v)))
        (?O "To HTML file and open"
            (lambda (a s v _b)
              (let ((file (ox-talk-handout-export-to-html a s v)))
                (unless a (browse-url-of-file (expand-file-name file))))))
        (?c "Copy HTML for Canvas"
            (lambda (_a s v _b) (ox-talk-handout-copy-for-canvas s v)))
        (?u "Upload to Canvas as a page"
            (lambda (_a s _v _b) (ox-talk-handout-upload-to-canvas nil s)))
        (?p "To PDF file"
            (lambda (a s v _b) (ox-talk-handout-export-to-pdf a s v)))
        (?o "To PDF file and open"
            (lambda (a s v _b)
              (let ((file (ox-talk-handout-export-to-pdf a s v)))
                (unless a (org-open-file file)))))
        (?t "To Typst file"
            (lambda (a s v _b) (ox-talk-handout-export-to-typst a s v)))
        (?T "To Typst buffer"
            (lambda (a s v _b) (ox-talk-handout-export-to-buffer a s v)))))
  :options-alist
  '((:subtitle "SUBTITLE" nil nil parse)
    (:handout-slides "HANDOUT_SLIDES" nil ox-talk-handout-slides t)
    (:handout-images-default "HANDOUT_IMAGES" nil ox-talk-handout-images t)
    ;; Tags such as :noslide: are for the presentation.
    (:with-tags nil "tags" nil)
    (:with-toc nil "toc" nil))
  :translate-alist
  '((citation-reference . ox-talk-handout--typst-citation-reference)
    (keyword . ox-talk-handout--typst-keyword)
    (link . ox-talk-handout--typst-link)
    (plain-text . ox-talk-handout--typst-plain-text)
    (special-block . ox-talk-handout--typst-special-block)
    (template . ox-talk-handout--typst-template)))

(defun ox-talk-handout--typst-string (string)
  "Return STRING as a Typst string."
  (concat "\"" (replace-regexp-in-string "[\\\"]" "\\\\\\&"
                                         (substring-no-properties string))
          "\""))

(defun ox-talk-handout--typst-plain-text (text info)
  "Convert TEXT, escaping what `ox-rlr-typst' leaves alone.
INFO is the export state.  Without this, a bracket could end a slide early
and a cell holding \"- 20\" would become a list."
  (let ((text (org-rlr-typst-plain-text text info)))
    (setq text (replace-regexp-in-string "[][~<]" "\\\\\\&" text))
    (setq text (replace-regexp-in-string "//" "\\\\/\\\\/" text))
    (setq text (replace-regexp-in-string
                "^\\([ \t]*\\)\\([-+=/]\\)\\([ \t]\\|$\\)" "\\1\\\\\\2\\3" text))
    (replace-regexp-in-string "^\\([ \t]*[0-9]+\\)\\.\\([ \t]\\|$\\)"
                              "\\1\\\\.\\2" text)))

(defun ox-talk-handout--typst-keyword (keyword contents info)
  "Convert KEYWORD with CONTENTS; INFO is the export state."
  (if (string= (org-element-property :key keyword) "PRINT_BIBLIOGRAPHY")
      (ox-talk-handout--typst-bibliography info)
    (org-rlr-typst-keyword keyword contents info)))

(defun ox-talk-handout--typst-cells (slide info)
  "Return the contents of SLIDE as columns; INFO is the export state."
  (let ((cells (seq-filter
                #'org-string-nw-p
                (mapcar (lambda (e) (org-export-data e info))
                        (org-element-contents slide)))))
    (if (cdr cells)
        (format "#handout-cells(\n%s)"
                (mapconcat (lambda (c) (format "[\n%s\n],\n" (string-trim c)))
                           cells ""))
      (or (car cells) ""))))

(defun ox-talk-handout--typst-special-block (block contents info)
  "Convert BLOCK with CONTENTS; INFO is the export state.
Slides become boxes, \"cell\" blocks only hold a column together, and
any other block calls the Typst function of the same name."
  (let ((style (org-element-property :talk-style block))
        (title (org-string-nw-p
                (org-export-data (org-element-property :talk-title block) info)))
        (body (string-trim
               (if (org-element-property :talk-cells block)
                   (ox-talk-handout--typst-cells block info)
                 (or contents "")))))
    (cond
     ;; Everything on the slide was meant for iA Presenter alone.
     ((and style (string-empty-p body) (org-element-contents block)) "")
     ((equal style "boxed")
      (format "#handout-slide(%s)[\n%s\n]\n\n"
              (if title (format "title: [%s]" title) "") body))
     ((equal style "plain")
      (concat "#parbreak()\n" (and title (format "#strong[%s]\n\n" title)) body
              "\n#parbreak()\n"))
     ((ox-talk-block-p block "cell")
      (let ((heading (org-string-nw-p
                      (org-export-data (ox-talk-cell-title block) info))))
        (concat (and heading (format "#strong[%s]\n\n" heading)) body "\n\n")))
     (t (org-rlr-typst-special-block block contents info)))))

(defun ox-talk-handout--typst-link (link desc info)
  "Convert LINK with description DESC; INFO is the export state.
Images are limited in size.  Give one a size of its own with a line such
as \"#+attr_typst: :width 50%\"."
  (if (not (and (org-export-inline-image-p link org-html-inline-image-rules)
                (not desc)))
      (org-rlr-typst-link link desc info)
    (let ((path (org-element-property :path link)))
      (cond
       ((not (string= (org-element-property :type link) "file"))
        (let ((url (org-element-property :raw-link link)))
          (format "#link(%s)[%s]" (ox-talk-handout--typst-string url)
                  (ox-talk-handout--typst-plain-text url info))))
       ((not (file-exists-p path))
        (message "Handout: missing image left out: %s" path)
        "")
       (t
        (let* ((parent (org-element-lineage link 'paragraph))
               (caption (org-export-data (org-export-get-caption parent) info))
               (name (org-element-property :name parent))
               (options (mapconcat
                         (lambda (o) (format ", %s: %s" (car o) (cdr o)))
                         (org-rlr-typst--attrs parent) "")))
          (org-rlr-typst--figure-wrap
           (format "#handout-image(%s%s)"
                   (ox-talk-handout--typst-string
                    (if (file-name-absolute-p path) (expand-file-name path) path))
                   options)
           caption
           (and (org-string-nw-p name) (org-rlr-typst--label name)))))))))

(defun ox-talk-handout--lines (data)
  "Split DATA, Org objects from a keyword, into lines at each double backslash.
Return a list of lists of objects.  Org itself misreads a double backslash
that comes right before a word."
  (mapcar (lambda (line)
            (org-element-parse-secondary-string
             line (org-element-restriction 'keyword)))
          (split-string (ox-talk-text data)
                        "\\\\\\\\" t "[ \t\n]+")))

(defun ox-talk-handout--front-matter (info)
  "Return an alist of (NAME . LINES) for the title block of INFO.
LINES is as in `ox-talk-handout--lines'."
  (let* ((author (and (plist-get info :with-author) (plist-get info :author)))
         (author (and author (ox-talk-author-lines author)))
         (lines (lambda (data) (and data (ox-talk-handout--lines data)))))
    (seq-filter
     #'cdr
     `(("title" . ,(and (plist-get info :with-title)
                        (funcall lines (plist-get info :title))))
       ("subtitle" . ,(funcall lines (plist-get info :subtitle)))
       ("author" . ,(take 1 author))
       ;; The department, school, and so on.
       ("institute" . ,(cdr author))
       ("date" . ,(and (plist-get info :with-date)
                       (funcall lines (org-export-get-date info))))))))

(defun ox-talk-handout--typst-template (contents info)
  "Return the whole Typst document around CONTENTS; INFO is the export state."
  (let* ((front (ox-talk-handout--front-matter info))
         (author (cdr (assoc "author" front)))
         (join (lambda (lines separator)
                 (mapconcat (lambda (line) (string-trim (org-export-data line info)))
                            lines separator))))
    (concat
     (and (org-rlr-typst--uses-math-p info)
          (concat (plist-get info :rlr-typst-mitex-import) "\n\n"))
     ox-talk-handout-typst-template "\n"
     (and (assoc "title" front)
          (format "#set document(title: [%s])\n"
                  (funcall join (cdr (assoc "title" front)) " ")))
     (and author
          (format "#set document(author: %s)\n"
                  (ox-talk-handout--typst-string
                   (mapconcat #'ox-talk-text author ", "))))
     (and front
          (format "#handout-title(\n%s)\n\n"
                  (mapconcat (lambda (item)
                               (format "  %s: [%s],\n" (car item)
                                       (funcall join (cdr item) " \\ ")))
                             front "")))
     contents
     ;; Typst needs a bibliography to format citations, even if none is printed.
     (unless (ox-talk-handout--print-bibliography-p info)
       (when-let* ((bibliography (ox-talk-handout--typst-bibliography info)))
         (concat "\n#show bibliography: none\n" bibliography))))))

(defun ox-talk-handout--compile (file)
  "Compile the Typst FILE to PDF and return the PDF's name.
Images may be anywhere, so the whole disk is Typst's project folder."
  (let ((org-rlr-typst-compile-command
         (if (member "--root" org-rlr-typst-compile-command)
             org-rlr-typst-compile-command
           (append org-rlr-typst-compile-command '("--root" "/")))))
    (org-rlr-typst-compile file)))

;;; HTML

(org-cite-register-processor 'talk-handout-html
  :export-citation #'ox-talk-cite-citation
  :export-bibliography #'org-cite-basic-export-bibliography
  :cite-styles '((("text" "t")) (("author" "a")) (("noauthor" "na"))
                 (("nocite" "n")) (("nil"))))

(org-export-define-derived-backend 'talk-handout-html 'html
  :filters-alist
  '((:filter-options . ox-talk-handout--check-structure)
    (:filter-parse-tree . ox-talk-handout--prepare))
  :options-alist
  '((:subtitle "SUBTITLE" nil nil parse)
    (:handout-slides "HANDOUT_SLIDES" nil ox-talk-handout-slides t)
    (:handout-images-default "HANDOUT_IMAGES" nil ox-talk-handout-images t)
    (:cite-export "CITE_EXPORT" nil '((t talk-handout-html)))
    (:html-doctype "HTML_DOCTYPE" nil "html5")
    (:html-self-link-headlines nil nil nil)
    (:html-toplevel-hlevel nil nil 2)
    (:headline-levels nil "H" 5)
    (:section-numbers nil "num" nil)
    (:with-latex nil "tex" 'mathjax)
    (:with-smart-quotes nil "'" t)
    (:with-tags nil "tags" nil)
    (:with-toc nil "toc" nil))
  :translate-alist
  '((latex-environment . ox-talk-handout--html-math)
    (latex-fragment . ox-talk-handout--html-math)
    (link . ox-talk-handout--html-link)
    (paragraph . ox-talk-handout--html-paragraph)
    (special-block . ox-talk-handout--html-special-block)
    (table . ox-talk-handout--html-table)
    (table-cell . ox-talk-handout--html-table-cell)
    (template . ox-talk-handout--html-template)))

(defun ox-talk-handout--css (part)
  "Return the inline style of PART; see `ox-talk-handout-html-styles'."
  (or (cdr (assq part ox-talk-handout-html-styles)) ""))

(defun ox-talk-handout--html-attribute (text)
  "Return TEXT escaped for use in an HTML attribute."
  (replace-regexp-in-string
   "[ \t\n]+" " " (string-replace "\"" "&quot;" (org-html-encode-plain-text text))))

(defun ox-talk-handout--html-math (element _contents info)
  "Convert the math in ELEMENT; INFO is the export state.
A web page shows it with MathJax.  Canvas removes scripts, so there it is
written as Canvas's own equation editor does."
  (pcase-let ((`(,display . ,latex) (ox-talk-math element)))
    (if (not (plist-get info :handout-canvas))
        (format (if display "\\[%s\\]" "\\(%s\\)") (org-html-encode-plain-text latex))
      (let* ((latex (replace-regexp-in-string "[ \t\n]+" " " latex))
             (latex (if display (concat "\\displaystyle " latex) latex))
             (attribute (ox-talk-handout--html-attribute latex))
             (image (format "<img class=\"equation_image\" title=\"%s\" \
src=\"/equation_images/%s?scale=1\" alt=\"LaTeX: %s\" data-equation-content=\"%s\">"
                            attribute (url-hexify-string (url-hexify-string latex))
                            attribute attribute)))
        (if display
            (format "<span style=\"display: block; text-align: center; margin: 0.8em 0;\">%s</span>"
                    image)
          image)))))

(defun ox-talk-handout--html-link (link desc info)
  "Convert LINK with description DESC; INFO is the export state.
Canvas cannot show an image on this computer, so its place is marked."
  (if (or desc (not (org-export-inline-image-p link org-html-inline-image-rules)))
      (org-html-link link desc info)
    (let* ((path (org-element-property :path link))
           (local (string= (org-element-property :type link) "file"))
           (parent (org-element-lineage link 'paragraph))
           (caption (ox-talk-text (org-export-get-caption parent)))
           (attributes (org-export-read-attribute :attr_html parent))
           (width (plist-get (org-export-read-attribute :attr_typst parent) :width))
           (style (ox-talk-handout--css 'image)))
      (cond
       ((and local (not (file-exists-p path)))
        (message "Handout: missing image left out: %s" path)
        "")
       ((and local (plist-get info :handout-canvas))
        (cl-pushnew path (cdr (plist-get info :handout-images)) :test #'equal)
        (format "<span style=\"%s\">Image to add: %s</span>"
                (ox-talk-handout--css 'missing)
                (org-html-encode-plain-text (file-name-nondirectory path))))
       (t
        ;; A width in percent means the same on paper and on screen.
        (when (and width (string-match-p "\\`[0-9.]+%\\'" (format "%s" width)))
          (setq style (format "width: %s; height: auto;" width)))
        (org-html--format-image
         (if local (org-export-file-uri path) (org-element-property :raw-link link))
         (org-combine-plists
          (list :style style)
          (and (org-string-nw-p caption)
               (list :alt (ox-talk-handout--html-attribute caption)))
          attributes)
         info))))))

(defun ox-talk-handout--html-paragraph (paragraph contents info)
  "Convert PARAGRAPH with CONTENTS, centering a figure; INFO is the state."
  (if (and (string-empty-p (string-trim (or contents "")))
           (org-element-contents paragraph))
      ""
    (string-replace "class=\"figure\""
                    (format "class=\"figure\" style=\"%s\"" (ox-talk-handout--css 'figure))
                    (org-html-paragraph paragraph contents info))))

(defun ox-talk-handout--html-table (table contents info)
  "Convert TABLE with CONTENTS; INFO is the export state."
  (replace-regexp-in-string
   "\\`<table" (format "<table style=\"%s\"" (ox-talk-handout--css 'table))
   (org-html-table table contents info) t t))

(defun ox-talk-handout--html-table-cell (cell contents info)
  "Convert table CELL with CONTENTS; INFO is the export state."
  (let ((html (org-html-table-cell cell contents info))
        (align (org-export-table-cell-alignment cell info)))
    (if (string-match "\\`\n?<\\(t[hd]\\)" html)
        (replace-match
         (format "\\&%s"
                 (format " style=\"%s text-align: %s;\""
                         (ox-talk-handout--css
                          (if (string= (match-string 1 html) "th") 'header-cell 'data-cell))
                         align))
         t nil html)
      html)))

(defun ox-talk-handout--html-cells (slide info)
  "Return the contents of SLIDE as columns; INFO is the export state."
  (let* ((cells (seq-filter #'org-string-nw-p
                            (mapcar (lambda (e) (org-export-data e info))
                                    (org-element-contents slide))))
         (columns (if (= (length cells) 4) 2 (min 3 (length cells)))))
    (if (cdr cells)
        (format "<div style=\"%s\">\n%s</div>"
                (ox-talk-handout--css 'cells)
                (mapconcat
                 (lambda (cell)
                   (format "<div style=\"%s\">\n%s\n</div>\n"
                           ;; A little less than an equal share, for the gaps.
                           (format (ox-talk-handout--css 'cell) (- (/ 100 columns) 5))
                           (string-trim cell)))
                 cells ""))
      (or (car cells) ""))))

(defun ox-talk-handout--html-special-block (block contents info)
  "Convert BLOCK with CONTENTS; INFO is the export state."
  (let ((style (org-element-property :talk-style block))
        (title (org-string-nw-p
                (org-export-data (ox-talk-curl-quotes
                                  (org-element-property :talk-title block))
                                 info)))
        (body (string-trim
               (if (org-element-property :talk-cells block)
                   (ox-talk-handout--html-cells block info)
                 (or contents "")))))
    (cond
     ((and style (string-empty-p body) (org-element-contents block)) "")
     ((equal style "boxed")
      (format "<div class=\"slide\" style=\"%s\">\n%s%s\n</div>"
              (ox-talk-handout--css 'slide)
              (if title
                  (format "<p style=\"%s\"><strong>%s</strong></p>\n"
                          (ox-talk-handout--css 'title) title)
                "")
              body))
     ((equal style "plain")
      (concat (and title (format "<p><strong>%s</strong></p>\n" title)) body))
     ((ox-talk-block-p block "cell")
      (let ((heading (org-string-nw-p
                      (org-export-data
                       (ox-talk-curl-quotes (ox-talk-cell-title block)) info))))
        (concat (and heading (format "<p><strong>%s</strong></p>\n" heading)) body)))
     (t (org-html-special-block block contents info)))))

(defun ox-talk-handout--html-template (contents info)
  "Return the whole web page around CONTENTS; INFO is the export state."
  (let* ((front (ox-talk-handout--front-matter info))
         (title (cdr (assoc "title" front))))
    (concat
     "<!DOCTYPE html>\n"
     (format "<html lang=\"%s\">\n<head>\n" (plist-get info :language))
     "<meta charset=\"utf-8\">\n"
     "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
     (format "<title>%s</title>\n"
             (org-html-encode-plain-text
              (mapconcat #'ox-talk-text title " ")))
     "<style>\n" ox-talk-handout-html-css "</style>\n"
     (org-html--build-mathjax-config info)
     "</head>\n<body>\n"
     (and front
          (format "<header>\n%s</header>\n"
                  (mapconcat
                   (lambda (item)
                     (format (if (string= (car item) "title")
                                 "<h1>%2$s</h1>\n"
                               "<p class=\"%s\">%s</p>\n")
                             (car item)
                             (mapconcat (lambda (line)
                                          (string-trim (org-export-data line info)))
                                        (cdr item) "<br>")))
                   front "")))
     contents "\n</body>\n</html>\n")))

;;; Canvas

(defun ox-talk-handout--drop-ids (html)
  "Remove from HTML the ids Org made up, unless a link uses them.
They change with every export, and would fill a page's history in Canvas."
  (replace-regexp-in-string
   " id=\"\\(?:outline-container-\\|text-\\)?org[0-9a-f]+\""
   (lambda (match)
     (let ((id (substring match 5 -1)))
       (if (string-search (format "href=\"#%s\"" id) html) match "")))
   html t t))

(defun ox-talk-handout--canvas-html (&optional subtreep visible-only)
  "Return the handout as HTML for a Canvas page, without its title.
SUBTREEP and VISIBLE-ONLY are as in `org-export-as'."
  (let* ((images (list 'images))
         (html (org-export-as 'talk-handout-html subtreep visible-only t
                              (list :handout-canvas t :handout-images images))))
    (when (cdr images)
      (message "Handout: add these images in Canvas: %s"
               (mapconcat #'file-name-nondirectory (reverse (cdr images)) ", ")))
    (string-trim (ox-talk-handout--drop-ids html))))

;;; Commands

;;;###autoload
(defun ox-talk-handout-export-to-html (&optional async subtreep visible-only)
  "Export the current lecture's handout to an HTML file.
ASYNC, SUBTREEP, and VISIBLE-ONLY are as in `org-export-to-file'.  Return
the file's name."
  (interactive)
  (let ((org-export-coding-system 'utf-8-unix))
    (org-export-to-file 'talk-handout-html
        (ox-talk-handout--output-name ".html" subtreep)
      async subtreep visible-only)))

;;;###autoload
(defun ox-talk-handout-copy-for-canvas (&optional subtreep visible-only)
  "Copy the current lecture's handout as HTML for Canvas.
Paste it into the HTML editor of a Canvas page.  SUBTREEP and VISIBLE-ONLY
are as in `org-export-as'."
  (interactive)
  (kill-new (ox-talk-handout--canvas-html subtreep visible-only))
  (message "%sCopied; paste it into the HTML editor in Canvas"
           (if-let* ((last (current-message))
                     ((string-prefix-p "Handout: add" last)))
               (concat last "\n")
             "")))

(declare-function canvas-page-upload "canvas-page" (&optional publish))
(declare-function canvas-page-upload-subtree "canvas-page" (&optional publish))

;;;###autoload
(defun ox-talk-handout-upload-to-canvas (&optional publish subtreep)
  "Upload the current lecture's handout to Canvas as a page.
This is `canvas-page-upload' with the handout as the page: use it instead
of that command, which would include speaker notes.  With a prefix argument
PUBLISH, publish the page.  With SUBTREEP, upload the subtree at point."
  (interactive "P")
  (require 'canvas-page)
  (cl-letf (((symbol-function 'canvas-org-export-body)
             #'ox-talk-handout--canvas-html))
    (if subtreep
        (canvas-page-upload-subtree publish)
      (canvas-page-upload publish))))

;;;###autoload
(defun ox-talk-handout-export-to-buffer (&optional async subtreep visible-only)
  "Export the current lecture's handout to a Typst buffer.
ASYNC, SUBTREEP, and VISIBLE-ONLY are as in `org-export-to-buffer'."
  (interactive)
  (org-export-to-buffer 'talk-handout-typst "*Org Handout Export*"
    async subtreep visible-only))

;;;###autoload
(defun ox-talk-handout-export-to-typst (&optional async subtreep visible-only)
  "Export the current lecture's handout to a Typst file.
ASYNC, SUBTREEP, and VISIBLE-ONLY are as in `org-export-to-file'.  Return
the file's name."
  (interactive)
  (let ((org-export-coding-system 'utf-8-unix))
    (org-export-to-file 'talk-handout-typst
        (ox-talk-handout--output-name ".typ" subtreep)
      async subtreep visible-only)))

;;;###autoload
(defun ox-talk-handout-export-to-pdf (&optional async subtreep visible-only)
  "Export the current lecture's handout to a PDF file.
ASYNC, SUBTREEP, and VISIBLE-ONLY are as in `org-export-to-file'.  Return
the file's name."
  (interactive)
  (let ((org-export-coding-system 'utf-8-unix))
    (org-export-to-file 'talk-handout-typst
        (ox-talk-handout--output-name ".typ" subtreep)
      async subtreep visible-only nil nil #'ox-talk-handout--compile)))

(provide 'ox-talk-handout)
;;; ox-talk-handout.el ends here
