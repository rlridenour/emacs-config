;;; ox-ia-presenter.el --- Export Org lectures to iA Presenter -*- lexical-binding: t; -*-

;; Author: Randy Ridenour
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (org "9.7"))
;; Keywords: outlines, text

;;; Commentary:

;; Export the slides, speaker notes, and headlines of an Org file to the
;; Markdown that iA Presenter reads.  Handout text is left out.  See
;; `ox-talk-core' for how a file is sorted.
;;
;; In iA Presenter a plain paragraph is a speaker note, and a line that
;; starts with a tab is shown on the slide.  Images, tables, code blocks,
;; and display math are shown even without a tab.  So the converters below
;; mark each line of the latter kind with an invisible character.  Then:
;;
;; - on a slide, unmarked lines get a tab, and marked lines do not;
;; - in a note, marked lines are dropped, so they cannot reach the screen.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'oc-basic)
(require 'ox-md)
(require 'ox-talk-core)

(defgroup ox-ia-presenter nil
  "Export Org files to iA Presenter."
  :tag "Org Export iA Presenter"
  :group 'org-export)

(defcustom ox-ia-presenter-title-level 1
  "Heading level of the title slide."
  :type 'integer)

(defcustom ox-ia-presenter-section-level 2
  "Heading level of a slide made from a level 1 headline."
  :type 'integer)

(defcustom ox-ia-presenter-subsection-level 3
  "Heading level of a slide made from a level 2 headline."
  :type 'integer)

(defcustom ox-ia-presenter-slide-level 3
  "Heading level of the title of a slide block."
  :type 'integer)

(defcustom ox-ia-presenter-caption-level 4
  "Heading level of an image's caption, written below the image."
  :type 'integer)

(defcustom ox-ia-presenter-logo nil
  "Default logo for the title slide: an image file or URL, or nil.
It may be followed by image options, as in \"~/logo.png :size cover\".
A \"#+logo:\" line in a file overrides this, and an empty one means no
logo."
  :type '(choice (const :tag "None" nil) string))

(defcustom ox-ia-presenter-layouts
  '("Cover" "Title" "Section" "Default" "Split" "Grid" "Columns"
    "Title-and-Columns" "Caption" "Caption-Top" "Image")
  "Layout names known to iA Presenter.
The linter warns about others.  These are the names in version 2.1.7."
  :type '(repeat string))

(defcustom ox-ia-presenter-image-options
  '("size" "x" "y" "background" "filter" "opacity" "title" "alt" "class")
  "Options allowed on an \"#+attr_presenter:\" line.
The linter warns about others."
  :type '(repeat string))

(defcustom ox-ia-presenter-image-regexp
  "\\.\\(?:png\\|jpe?g\\|gif\\|svg\\|webp\\|heic\\|tiff?\\|avif\\|mp4\\|mov\\|m4v\\)\\'"
  "Regexp matching the paths of files shown as images or video."
  :type 'regexp)

(defcustom ox-ia-presenter-cite-export '((t ia-presenter))
  "Citation processor, in the format of `org-cite-export-processors'.
The default writes (Pascal 1670, 233).  Org's `csl' processor writes
HTML in this backend, and its `basic' processor writes full names.  A
\"#+cite_export:\" line in a file overrides this."
  :type 'sexp)

(defcustom ox-ia-presenter-application "iA Presenter"
  "Name of the macOS application that opens exported files."
  :type 'string)

(defcustom ox-ia-presenter-document-directory nil
  "Folder for exported iA Presenter documents.
If nil, a document goes next to its Org file.  To present from an iPad
or iPhone, use a folder that syncs, such as iA Presenter's own:
\"~/Library/Mobile Documents/iCloud~net~ia~presenter/Documents\"."
  :type '(choice (const :tag "Next to the Org file" nil) directory))

(defcustom ox-ia-presenter-template "helvetica"
  "Theme of a new document: a theme's name in lower case.
Changing the theme in the app is safe; later exports keep it."
  :type 'string)

(defcustom ox-ia-presenter-preset "Light"
  "Theme preset of a new document."
  :type 'string)

(defcustom ox-ia-presenter-state-file
  (locate-user-emacs-file "ox-ia-presenter-state.eld")
  "File recording what was last exported to each document.
It is how an export can tell that a document was edited in the app."
  :type 'file)

(defvar ox-ia-presenter--document nil
  "Non-nil while exporting to a native document.
A plist: :directory is its assets folder, :ours the names of images from
the last export, and :files a list whose cdr collects (NAME . SOURCE).")

(defconst ox-ia-presenter--slide-options '("layout" "cells")
  "Options allowed on a \"#+begin_slide\" line.")

;;; Line markers

;; Private-use characters, all removed before the text is written.

(defconst ox-ia-presenter--shown "\uE000"
  "Starts a line that iA Presenter shows even without a tab.")

(defconst ox-ia-presenter--break "\uE001"
  "Stands for an intended line break within a paragraph.")

(defconst ox-ia-presenter--raw "\uE002"
  "Starts a line of raw Markdown, which is never changed.")

(defconst ox-ia-presenter--script "\uE003"
  "Surrounds a subscript or superscript that must be written as math.")

(defun ox-ia-presenter--finish-scripts (text)
  "Turn the marked subscripts and superscripts in TEXT into math.
The word before one goes inside the dollar signs, because iA Presenter
does not start math right after a letter."
  (let ((mark ox-ia-presenter--script) (case-fold-search nil))
    (replace-regexp-in-string
     (format "\\([[:alnum:]]*\\)%s\\([^%s]*\\)%s" mark mark mark)
     (lambda (match)
       (let* ((parts (save-match-data (split-string match mark)))
              (base (car parts)))
         (format "$%s%s$"
                 (if (length> base 1) (format "\\mathrm{%s}" base) base)
                 (cadr parts))))
     ;; Two in a row share one pair of dollar signs.
     (string-replace (concat mark mark) "" text) t t)))

(defun ox-ia-presenter--mark (marker text)
  "Put MARKER at the start of every line of TEXT."
  (mapconcat (lambda (line) (concat marker line)) (split-string text "\n") "\n"))

(defun ox-ia-presenter--marked-p (line)
  "Return the marker that LINE starts with, if any."
  (cond ((string-prefix-p ox-ia-presenter--shown line) ox-ia-presenter--shown)
        ((string-prefix-p ox-ia-presenter--raw line) ox-ia-presenter--raw)))

(defun ox-ia-presenter--prefix (text first rest)
  "Prefix the unmarked lines of TEXT.
The first line gets FIRST and later lines get REST."
  (let ((prefix first))
    (mapconcat (lambda (line)
                 (prog1 (cond ((ox-ia-presenter--marked-p line) line)
                              ((string-empty-p line) (string-trim-right prefix))
                              (t (concat prefix line)))
                   (setq prefix rest)))
               (split-string text "\n") "\n")))

(defun ox-ia-presenter--on-slide (text)
  "Return TEXT as the audience should see it, with tabs."
  (mapconcat (lambda (line)
               (if (ox-ia-presenter--marked-p line) (substring line 1)
                 (concat "\t" line)))
             (split-string text "\n") "\n"))

(defun ox-ia-presenter--in-note (text)
  "Return TEXT without the lines that the audience would see.
Return nil if nothing is left."
  (let ((lines (cl-loop for line in (split-string text "\n")
                        for marker = (ox-ia-presenter--marked-p line)
                        unless (equal marker ox-ia-presenter--shown)
                        collect (if marker (substring line 1) line))))
    (org-string-nw-p (string-trim (string-join lines "\n") "\n+" "\n+"))))

(defun ox-ia-presenter--strings (elements info)
  "Export each of ELEMENTS and return the non-empty strings.
INFO is the export state."
  (delq nil
        (mapcar (lambda (e)
                  (let ((s (org-export-data e info)))
                    (org-string-nw-p (string-trim s "\n+" "\n+"))))
                elements)))

;;; Building the tree

(defun ox-ia-presenter--split-lines (value)
  "Split VALUE, the parsed value of a keyword, at each \"\\\\\\\\\".
Return a list of lists of objects."
  (let ((string (if (stringp value) value (org-element-interpret-data value))))
    ;; Splitting the text avoids reading \"\\\\Oklahoma\" as a LaTeX macro.
    (mapcar (lambda (s)
              (org-element-parse-secondary-string
               (string-trim (substring-no-properties s))
               (org-element-restriction 'keyword)))
            (split-string string "\\\\\\\\\\|\n" t "[ \t]+"))))

(defun ox-ia-presenter--paragraph (objects)
  "Return a paragraph element containing OBJECTS."
  (apply #'org-element-create 'paragraph nil objects))

(defun ox-ia-presenter--parse-logo (value)
  "Parse VALUE, the text of a \"#+logo:\" line.
Return a cons (PATH . OPTIONS), as `ox-talk-parse-slide-line' does, or
nil if there is no path.  The path may be written as an Org link."
  (pcase-let ((`(,path . ,options) (ox-talk-parse-slide-line value)))
    (when path
      (cons (replace-regexp-in-string
             "\\`\\[\\[\\(?:file:\\)?\\([^]]*\\)\\].*\\'\\|\\`file:" "\\1" path)
            options))))

(defun ox-ia-presenter--logo (value)
  "Return an element showing the logo described by VALUE, or nil."
  (pcase-let ((`(,path . ,options) (ox-ia-presenter--parse-logo value)))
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

(defun ox-ia-presenter--front (info)
  "Return the title slide's content for `ox-talk-classify', or nil.
INFO is the export state."
  (let* ((title (and (plist-get info :with-title) (plist-get info :title)))
         (lines
          (mapcan
           (lambda (value) (and value (ox-ia-presenter--split-lines value)))
           (list (plist-get info :subtitle)
                 (and (plist-get info :with-author) (plist-get info :author))
                 (plist-get info :institute)
                 (and (plist-get info :with-date)
                      (org-export-get-date info))))))
    (when title
      (list :title (apply #'append
                          (cdr (cl-mapcan (lambda (l) (list '(" ") l))
                                          (ox-ia-presenter--split-lines title))))
            :content (append (mapcar #'ox-ia-presenter--paragraph lines)
                             (when-let* ((logo (ox-ia-presenter--logo
                                                (plist-get info :logo))))
                               (list logo)))))))

(defun ox-ia-presenter--container (type children &rest properties)
  "Return a special block of TYPE with PROPERTIES, containing CHILDREN."
  (apply #'org-element-create 'special-block
         (append (list :type type) properties)
         (mapcar #'org-element-extract children)))

(defun ox-ia-presenter--build-tree (tree _backend info)
  "Replace TREE with one that holds only slides and their notes.
Each child is a \"talk-slide\" block holding a \"talk-title\", a
\"talk-content\", and a \"talk-notes\" block.  Handout text is gone before
anything is converted.  INFO is the export state."
  (let ((slides (plist-get (ox-talk-classify tree (ox-ia-presenter--front info))
                           :slides)))
    (apply #'org-element-create 'org-data nil
           (mapcar
            (lambda (slide)
              (ox-ia-presenter--container
               "talk-slide"
               (list (ox-ia-presenter--container
                      "talk-title"
                      (and (plist-get slide :title)
                           (list (ox-ia-presenter--paragraph
                                  (plist-get slide :title)))))
                     (ox-ia-presenter--container
                      "talk-content" (plist-get slide :content))
                     (ox-ia-presenter--container
                      "talk-notes" (plist-get slide :notes)))
               :talk-slide slide))
            slides))))

(defun ox-ia-presenter--check-structure (info _backend)
  "Stop the export if a slide or note block is broken.
This looks at the buffer after include files have been added.  Return
INFO."
  (when-let* ((problems (ox-talk-structure-problems)))
    (user-error "Export stopped; these blocks would be lost (lines counted \
after includes):\n%s"
                (mapconcat (lambda (p) (format "line %d: %s" (car p) (cdr p)))
                           problems "\n")))
  info)

;;; Backend

(org-export-define-derived-backend 'ia-presenter 'md
  :filters-alist
  '((:filter-options . ox-ia-presenter--check-structure)
    (:filter-parse-tree . ox-ia-presenter--build-tree))
  :menu-entry
  '(?p "Export to iA Presenter"
       ((?P "To temporary buffer"
            (lambda (a s v b) (ox-ia-presenter-export-to-buffer a s v b)))
        (?p "To Markdown file"
            (lambda (a s v b) (ox-ia-presenter-export-to-file a s v b)))
        (?c "To clipboard"
            (lambda (a s v b) (ox-ia-presenter-copy a s v b)))
        (?d "To document"
            (lambda (a s v b) (ox-ia-presenter-export-to-document a s v b)))
        (?o "To document and open"
            (lambda (a s v b) (ox-ia-presenter-export-and-open a s v b)))))
  :options-alist
  '((:subtitle "SUBTITLE" nil nil parse)
    (:institute "INSTITUTE" nil nil parse)
    (:logo "LOGO" nil ox-ia-presenter-logo t)
    (:cite-export "CITE_EXPORT" nil ox-ia-presenter-cite-export)
    ;; The HTML backend would otherwise re-indent the result.
    (:html-indent nil nil nil))
  :translate-alist
  '((babel-call . ox-ia-presenter--nothing)
    (bold . ox-ia-presenter--bold)
    (center-block . ox-ia-presenter--group)
    (clock . ox-ia-presenter--nothing)
    (code . ox-ia-presenter--code)
    (diary-sexp . ox-ia-presenter--nothing)
    (drawer . ox-ia-presenter--group)
    (dynamic-block . ox-ia-presenter--group)
    (entity . ox-ia-presenter--entity)
    (example-block . ox-ia-presenter--code-block)
    (export-block . ox-ia-presenter--export-block)
    (export-snippet . ox-ia-presenter--export-snippet)
    (fixed-width . ox-ia-presenter--code-block)
    (footnote-definition . ox-ia-presenter--nothing)
    (footnote-reference . ox-ia-presenter--nothing)
    (horizontal-rule . ox-ia-presenter--nothing)
    (inline-src-block . ox-ia-presenter--code)
    (inlinetask . ox-ia-presenter--nothing)
    (inner-template . ox-ia-presenter--template)
    (italic . ox-ia-presenter--italic)
    (item . ox-ia-presenter--item)
    (keyword . ox-ia-presenter--keyword)
    (latex-environment . ox-ia-presenter--latex-environment)
    (latex-fragment . ox-ia-presenter--latex-fragment)
    (line-break . ox-ia-presenter--line-break)
    (link . ox-ia-presenter--link)
    (node-property . ox-ia-presenter--nothing)
    (paragraph . ox-ia-presenter--paragraph-text)
    (plain-list . ox-ia-presenter--group)
    (plain-text . ox-ia-presenter--plain-text)
    (planning . ox-ia-presenter--nothing)
    (property-drawer . ox-ia-presenter--nothing)
    (quote-block . ox-ia-presenter--quote-block)
    (radio-target . ox-ia-presenter--contents)
    (special-block . ox-ia-presenter--special-block)
    (src-block . ox-ia-presenter--code-block)
    (statistics-cookie . ox-ia-presenter--statistics-cookie)
    (strike-through . ox-ia-presenter--strike-through)
    (subscript . ox-ia-presenter--subscript)
    (superscript . ox-ia-presenter--superscript)
    (table . ox-ia-presenter--table)
    (table-cell . ox-ia-presenter--contents)
    (table-row . ox-ia-presenter--contents)
    (target . ox-ia-presenter--nothing)
    (template . ox-ia-presenter--template)
    (timestamp . ox-ia-presenter--timestamp)
    (underline . ox-ia-presenter--italic)
    (verbatim . ox-ia-presenter--code)
    (verse-block . ox-ia-presenter--verse-block)))

;;; Slides

(defun ox-ia-presenter--special-block (block _contents info)
  "Convert a special BLOCK.  INFO is the export state."
  (if (string= (org-element-property :type block) "talk-slide")
      (ox-ia-presenter--slide block info)
    (string-join (ox-ia-presenter--strings (org-element-contents block) info)
                 "\n")))

(defun ox-ia-presenter--slide (block info)
  "Return the Markdown for the \"talk-slide\" BLOCK.
INFO is the export state."
  (pcase-let*
      ((slide (org-element-property :talk-slide block))
       (`(,title ,content ,notes) (org-element-contents block))
       (level (pcase (plist-get slide :kind)
                ('title ox-ia-presenter-title-level)
                ('section ox-ia-presenter-section-level)
                ('subsection ox-ia-presenter-subsection-level)
                (_ ox-ia-presenter-slide-level)))
       (heading
        ;; Convert the objects, not their paragraph: nothing in a heading
        ;; is at the start of a line, so nothing there needs escaping.
        (when-let* ((text (org-string-nw-p
                           (org-export-data
                            (org-element-contents
                             (car (org-element-contents title)))
                            info))))
          (concat (make-string level ?#) " "
                  (string-trim
                   (replace-regexp-in-string
                    (concat "[ \n" ox-ia-presenter--break
                            ox-ia-presenter--shown "]+")
                    " " text)))))
       ;; The logo gets its own cell, which puts it to the right of the text.
       (logo (seq-filter (lambda (e) (ox-talk-block-p e "talk-logo"))
                         (org-element-contents content)))
       (shown (cons heading
                    (mapcar #'ox-ia-presenter--on-slide
                            (ox-ia-presenter--strings
                             (seq-difference (org-element-contents content)
                                             logo #'eq)
                             info))))
       (cells (member (ox-talk-option slide "cells") '("yes" "t" "true")))
       (layout (org-string-nw-p (ox-talk-option slide "layout"))))
    (ox-ia-presenter--finish-scripts
     (string-join
     (delq nil
           (append
            (list (and layout (concat "Layout: " layout))
                  (org-string-nw-p
                   (string-join (delq nil shown) (if cells "\n\n" "\n"))))
            (mapcar #'ox-ia-presenter--on-slide
                    (ox-ia-presenter--strings logo info))
            (mapcar #'ox-ia-presenter--in-note
                    (ox-ia-presenter--strings
                     (org-element-contents notes) info))))
     "\n\n"))))

(defun ox-ia-presenter--template (contents info)
  "Return the whole document.
CONTENTS is ignored: the slides are joined here, from INFO, so that the
separators are exact."
  (ignore contents)
  (concat (string-join
           (ox-ia-presenter--strings
            (org-element-contents (plist-get info :parse-tree)) info)
           "\n\n---\n\n")
          "\n"))

;;; Elements

(defun ox-ia-presenter--nothing (&rest _)
  "Return an empty string, for things that are not exported."
  "")

(defun ox-ia-presenter--contents (_element contents _info)
  "Return CONTENTS unchanged."
  (or contents ""))

(defun ox-ia-presenter--group (element _contents info)
  "Export the children of ELEMENT, one after another.
INFO is the export state."
  (string-join (ox-ia-presenter--strings (org-element-contents element) info)
               "\n"))

(defun ox-ia-presenter--escape-line (line)
  "Escape the start of LINE if iA Presenter would read it as markup."
  (if (and (not (ox-ia-presenter--marked-p line))
           (string-match-p
            "\\`\\(?://\\|#\\|---\\|===\\|>\\||\\|[-+][ \t]\\)" line))
      (concat "\\" line)
    (replace-regexp-in-string "\\`\\([0-9]+\\)\\([.)]\\)\\([ \t]\\)"
                              "\\1\\\\\\2\\3" line)))

(defun ox-ia-presenter--paragraph-text (_paragraph contents _info)
  "Join CONTENTS into one line.
Only intended breaks, images, and display math start new lines."
  (let ((text (replace-regexp-in-string "[ \t]*\n[ \t]*" " " (or contents ""))))
    (mapconcat #'ox-ia-presenter--escape-line
               (split-string text ox-ia-presenter--break t "[ \t]+")
               "\n")))

(defun ox-ia-presenter--item-number (item)
  "Return the number of ITEM in its ordered list."
  (let ((number 0))
    (cl-dolist (other (org-element-contents (org-element-parent item)))
      (setq number (or (org-element-property :counter other) (1+ number)))
      (when (eq other item) (cl-return number)))))

(defun ox-ia-presenter--item (item _contents info)
  "Convert a list ITEM.  INFO is the export state."
  (let* ((ordered (eq (org-element-property :type (org-element-parent item))
                      'ordered))
         (bullet (if ordered
                     (format "%d. " (ox-ia-presenter--item-number item))
                   "- "))
         (box (pcase (org-element-property :checkbox item)
                ('on "[x] ") ('nil "") (_ "[ ] ")))
         (tag (org-element-property :tag item))
         (label (if tag (format "**%s:** " (org-export-data tag info)) ""))
         (body (string-join
                (ox-ia-presenter--strings (org-element-contents item) info)
                "\n"))
         (start (concat bullet box label)))
    (if (ox-ia-presenter--marked-p body)
        (concat (and (org-string-nw-p label) (concat (string-trim start) "\n"))
                body)
      ;; Four spaces, not a tab: in a note, a tab would show the line.
      (string-trim-right (ox-ia-presenter--prefix body start "    ")))))

(defun ox-ia-presenter--quote-block (block _contents info)
  "Convert a quotation BLOCK.  INFO is the export state."
  (ox-ia-presenter--prefix
   (string-join (ox-ia-presenter--strings (org-element-contents block) info)
                "\n\n")
   "> " "> "))

(defun ox-ia-presenter--verse-block (_block contents _info)
  "Keep the lines of a verse block's CONTENTS."
  (mapconcat #'ox-ia-presenter--escape-line
             (split-string (or contents "")
                           (concat "[\n" ox-ia-presenter--break "]") t "[ \t]+")
             "\n"))

(defun ox-ia-presenter--code-block (element _contents info)
  "Convert a source, example, or fixed-width ELEMENT to a fenced block.
INFO is the export state."
  (ignore info)
  (let* ((code (string-trim-right
                (if (eq (org-element-type element) 'fixed-width)
                    (org-remove-indentation (org-element-property :value element))
                  (car (org-export-unravel-code element)))))
         (longest (apply #'max 2 (mapcar #'length
                                         (let (runs (start 0))
                                           (while (string-match "`+" code start)
                                             (push (match-string 0 code) runs)
                                             (setq start (match-end 0)))
                                           runs))))
         (fence (make-string (1+ longest) ?`)))
    (ox-ia-presenter--mark
     ox-ia-presenter--shown
     (concat fence (or (org-element-property :language element) "") "\n"
             code "\n" fence))))

(defun ox-ia-presenter--remove-spaces (text)
  "Remove the leading spaces that all lines of TEXT share.
Unlike `org-remove-indentation', keep tabs, which show text on a slide."
  (let* ((lines (split-string text "\n"))
         (common (cl-loop for line in lines
                          when (org-string-nw-p line)
                          minimize (progn (string-match "\\` *" line)
                                          (match-end 0)))))
    (mapconcat (lambda (line)
                 (if (org-string-nw-p line) (substring line (or common 0)) ""))
               lines "\n")))

(defun ox-ia-presenter--export-block (block _contents _info)
  "Pass on a raw export BLOCK meant for this backend or for Markdown."
  (if (member (org-element-property :type block)
              '("IA-PRESENTER" "MD" "MARKDOWN"))
      (ox-ia-presenter--mark
       ox-ia-presenter--raw
       (string-trim-right
        (ox-ia-presenter--remove-spaces (org-element-property :value block))))
    ""))

(defun ox-ia-presenter--keyword (keyword _contents _info)
  "Pass on a raw \"#+ia-presenter:\" KEYWORD and drop all others."
  (if (string= (org-element-property :key keyword) "IA-PRESENTER")
      (concat ox-ia-presenter--raw (org-element-property :value keyword))
    ""))

(defun ox-ia-presenter--latex-environment (environment _contents _info)
  "Convert a LaTeX ENVIRONMENT to display math on one line."
  (let ((case-fold-search nil)
        (value (string-trim (org-element-property :value environment))))
    (pcase-dolist (`(,from . ,to) '(("align" . "aligned")
                                    ("gather" . "gathered")))
      (setq value (replace-regexp-in-string
                   (format "\\\\\\(begin\\|end\\){%s\\*?}" from)
                   (format "\\\\\\1{%s}" to) value)))
    (setq value (replace-regexp-in-string
                 "\\\\\\(?:begin\\|end\\){\\(?:equation\\|displaymath\\)\\*?}"
                 "" value))
    (concat ox-ia-presenter--shown "$$"
            (string-trim (replace-regexp-in-string "[ \t]*\n[ \t]*" " " value))
            "$$")))

(defun ox-ia-presenter--table-cookies (table)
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

(defun ox-ia-presenter--table (table _contents info)
  "Convert TABLE to a pipe table.  INFO is the export state.
The first row is the header, with or without a rule below it, because
iA Presenter's tables always have one."
  (if (eq (org-element-property :type table) 'table.el)
      (ox-ia-presenter--mark
       ox-ia-presenter--shown
       (concat "```\n" (string-trim-right (org-element-property :value table))
               "\n```"))
    (let* ((skip (if (org-export-table-has-special-column-p table) 1 0))
           (cookies (ox-ia-presenter--table-cookies table))
           (rows
            (cl-loop
             for row in (org-element-contents table)
             when (and (eq (org-element-property :type row) 'standard)
                       (not (org-export-table-row-is-special-p row info)))
             collect
             (mapcar (lambda (cell)
                       (ox-ia-presenter--table-text
                        (org-export-data (org-element-contents cell) info)))
                     (nthcdr skip (org-element-contents row)))))
           (width (apply #'max 0 (mapcar #'length rows)))
           (line (lambda (cells) (concat "| " (string-join cells " | ") " |")))
           (rule (cl-loop for column from skip below (+ skip width)
                          collect (pcase (cdr (assq column cookies))
                                    ("c" ":-:") ("r" "--:") (_ ":--")))))
      (if (null rows) ""
        (ox-ia-presenter--mark
         ox-ia-presenter--shown
         (string-join
          (append (list (funcall line (car rows))
                        (concat "|" (string-join rule "|") "|"))
                  (mapcar line (cdr rows)))
          "\n"))))))

(defun ox-ia-presenter--table-text (text)
  "Make TEXT safe for a table cell."
  (setq text (replace-regexp-in-string
              (concat "[\n" ox-ia-presenter--break ox-ia-presenter--shown "]+")
              " " text))
  (string-trim (replace-regexp-in-string "|" "\\|" text t t)))

;;; Objects

(defun ox-ia-presenter--bold (_bold contents _info)
  "Convert bold CONTENTS."
  (format "**%s**" contents))

(defun ox-ia-presenter--italic (_italic contents _info)
  "Convert italic or underlined CONTENTS.
iA Presenter has no underlining."
  (format "*%s*" contents))

(defun ox-ia-presenter--strike-through (_strike contents _info)
  "Convert struck-through CONTENTS."
  (format "~~%s~~" contents))

(defun ox-ia-presenter--code (object _contents _info)
  "Convert OBJECT, which is code, verbatim text, or inline source."
  (let ((value (org-element-property :value object)))
    (if (string-match-p "`" value) (format "`` %s ``" value)
      (format "`%s`" value))))

(defconst ox-ia-presenter--subscripts
  (cl-mapcar #'cons "0123456789+-=()aeijkmnoprstuvx" "₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ₐₑᵢⱼₖₘₙₒₚᵣₛₜᵤᵥₓ")
  "Characters with a Unicode subscript form.")

(defconst ox-ia-presenter--superscripts
  (cl-mapcar #'cons "0123456789+-=()in" "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ⁱⁿ")
  "Characters with a Unicode superscript form.")

(defun ox-ia-presenter--script (contents table operator)
  "Convert CONTENTS with the characters in TABLE, or else to math.
OPERATOR is \"_\" or \"^\".  Characters are preferred, because they
also work next to other text."
  (let ((characters (mapcar (lambda (c) (cdr (assq c table))) contents)))
    (if (memq nil characters) (concat ox-ia-presenter--script operator "{" contents "}"
                                         ox-ia-presenter--script)
      (apply #'string characters))))

(defun ox-ia-presenter--subscript (_object contents _info)
  "Convert subscript CONTENTS."
  (ox-ia-presenter--script contents ox-ia-presenter--subscripts "_"))

(defun ox-ia-presenter--superscript (_object contents _info)
  "Convert superscript CONTENTS."
  (ox-ia-presenter--script contents ox-ia-presenter--superscripts "^"))

(defun ox-ia-presenter--entity (entity _contents _info)
  "Convert ENTITY to a Unicode character."
  (org-element-property :utf-8 entity))

(defun ox-ia-presenter--statistics-cookie (cookie _contents _info)
  "Return the text of COOKIE."
  (org-element-property :value cookie))

(defun ox-ia-presenter--timestamp (timestamp _contents _info)
  "Return TIMESTAMP as text, without its brackets."
  (replace-regexp-in-string "[][<>]" "" (org-timestamp-translate timestamp)))

(defun ox-ia-presenter--line-break (&rest _)
  "Return the marker for an intended line break."
  ox-ia-presenter--break)

(defun ox-ia-presenter--export-snippet (snippet _contents _info)
  "Pass on a raw export SNIPPET meant for this backend or for Markdown."
  (if (memq (org-export-snippet-backend snippet) '(ia-presenter md))
      (org-element-property :value snippet)
    ""))

(defun ox-ia-presenter--display-math-p (fragment)
  "Non-nil if the LaTeX FRAGMENT is display math."
  (string-match-p "\\`\\(?:\\\\\\[\\|\\$\\$\\)"
                  (org-element-property :value fragment)))

(defun ox-ia-presenter--latex-fragment (fragment _contents _info)
  "Convert the LaTeX FRAGMENT to math between dollar signs.
iA Presenter does not render the \\\\( and \\\\[ forms, and allows no space
just inside the dollar signs.  Display math goes on its own line."
  (let ((value (org-element-property :value fragment)))
    (cond ((ox-ia-presenter--display-math-p fragment)
           (concat ox-ia-presenter--break ox-ia-presenter--shown
                   "$$" (string-trim (substring value 2 -2)) "$$"
                   ox-ia-presenter--break))
          ((string-prefix-p "\\(" value)
           (format "$%s$" (string-trim (substring value 2 -2))))
          ((string-prefix-p "$" value) value)
          ;; A bare macro, such as \\Box, is only math inside delimiters.
          (t (format "$%s$" value)))))

(defun ox-ia-presenter--plain-text (text info)
  "Convert TEXT, escaping what iA Presenter would read as markup.
INFO is the export state."
  (when (plist-get info :with-smart-quotes)
    (setq text (org-export-activate-smart-quotes text :utf-8 info)))
  (setq text (replace-regexp-in-string "[`*_$\\]" "\\\\\\&" text))
  (setq text (replace-regexp-in-string "~~\\|==\\|\\[^\\|!\\[" "\\\\\\&" text))
  (setq text (replace-regexp-in-string "<[/!A-Za-z]" "\\\\\\&" text))
  (when (plist-get info :with-special-strings)
    (pcase-dolist (`(,from . ,to) '(("---" . "—") ("--" . "–") ("\\.\\.\\." . "…")
                                    ;; An optional hyphen, escaped above.
                                    ("\\\\\\\\-" . "")))
      (setq text (replace-regexp-in-string from to text t t))))
  (when (plist-get info :preserve-breaks)
    (setq text (replace-regexp-in-string "\n" ox-ia-presenter--break text)))
  text)

(defun ox-ia-presenter--image-p (link)
  "Non-nil if LINK shows an image or video: no description, right extension."
  (and (null (org-element-contents link))
       (member (org-element-property :type link) '("file" "http" "https"))
       (let ((case-fold-search t))
         (string-match-p ox-ia-presenter-image-regexp
                         (org-element-property :path link)))))

(defun ox-ia-presenter--image (link info)
  "Convert the image LINK, with its options on the lines below.
INFO is the export state."
  (let* ((parent (org-element-lineage link 'paragraph))
         (type (org-element-property :type link))
         (path (org-element-property :path link))
         (path (cond ((not (string= type "file")) (concat type ":" path))
                     ((file-name-absolute-p path) (expand-file-name path))
                     (t path)))
         (caption (and parent (org-export-get-caption parent)))
         (caption (and caption (string-trim (org-export-data caption info))))
         (options (and parent
                       (org-export-read-attribute :attr_presenter parent)))
         (local (string= type "file")))
    (concat
     ox-ia-presenter--break
     ox-ia-presenter--shown
     (cond
      ((null ox-ia-presenter--document)
       (format "![](%s)"
               ;; Parentheses would end the link early.
               (replace-regexp-in-string
                "[ ()]" (lambda (c) (format "%%%02X" (string-to-char c))) path)))
      ;; In a document, an image is a \"content block\": its path on a line.
      ((not local) path)
      (t (concat "/assets/"
                 (ox-ia-presenter--asset-name (expand-file-name path)))))
     (cl-loop for (key value) on options by #'cddr
              concat (concat ox-ia-presenter--break ox-ia-presenter--shown
                             (format "%s: %s" (substring (symbol-name key) 1)
                                     value)))
     (and (org-string-nw-p caption)
          (concat ox-ia-presenter--break ox-ia-presenter--shown
                  (make-string ox-ia-presenter-caption-level ?#) " " caption))
     ox-ia-presenter--break)))

(defun ox-ia-presenter--link (link desc info)
  "Convert LINK, with description DESC.  INFO is the export state.
Links to other places in the document become plain text, because their
targets may be in the handout."
  (let ((type (org-element-property :type link))
        (path (org-element-property :path link))
        (desc (org-string-nw-p desc)))
    (cond
     ((ox-ia-presenter--image-p link)
      ;; A document can't hold a missing image.  The linter reports it.
      (if (and ox-ia-presenter--document (string= type "file")
               (not (file-exists-p path)))
          ox-ia-presenter--break
        (ox-ia-presenter--image link info)))
     ((org-export-custom-protocol-maybe link desc 'md info))
     ((member type '("http" "https" "mailto"))
      (let ((url (concat type ":" path)))
        (if desc (format "[%s](%s)" desc url) (format "<%s>" url))))
     (desc)
     (t (ox-ia-presenter--plain-text
         (if (string= type "file") (file-name-nondirectory path)
           (string-trim-left path "[*#]+"))
         nil)))))

;;; Citations

(defun ox-ia-presenter--cite-author (entry)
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

(defun ox-ia-presenter--cite-reference (reference style info)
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
      (setq author (ox-ia-presenter--cite-author entry)
            year (or (org-string-nw-p
                      (org-export-data (org-cite-basic--get-year entry info) info))
                     "n.d.")))
    (setq author (ox-ia-presenter--plain-text author nil))
    (concat (if (string-empty-p prefix) "" (concat prefix " "))
            (pcase style
              ((or "text" "t") (format "%s (%s%s)" author year tail))
              ((or "author" "a") (concat author tail))
              ((or "noauthor" "na") (concat year tail))
              (_ (concat (string-trim (concat author " " year)) tail))))))

(defun ox-ia-presenter--cite-citation (citation style _backend info)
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
                                (ox-ia-presenter--cite-reference r style info))
                              (org-cite-get-references citation) "; ")
                             (funcall affix :suffix)))
                 " "))))
    (cond ((member style '("nocite" "n")) nil)
          ((member style '("text" "t" "author" "a")) body)
          (t (format "(%s)" body)))))

(org-cite-register-processor 'ia-presenter
  :export-citation #'ox-ia-presenter--cite-citation
  :export-bibliography (lambda (&rest _) "")
  :cite-styles '((("text" "t")) (("author" "a")) (("noauthor" "na"))
                 (("nocite" "n")) (("nil"))))

;;; Linter

(defun ox-ia-presenter--exported-p (element)
  "Non-nil if ELEMENT is not under a headline that is left out."
  (not (org-element-lineage-map element
           (lambda (h) (or (org-element-property :commentedp h)
                           (seq-intersection (org-element-property :tags h)
                                             org-export-exclude-tags)))
         'headline nil t)))

(defun ox-ia-presenter--block-above (element)
  "Return \"slide\" or \"note\" for the innermost such block around ELEMENT."
  (org-element-lineage-map element
      (lambda (b) (cond ((ox-talk-block-p b "slide") "slide")
                        ((ox-talk-block-p b "note") "note")))
    'special-block nil t))

(defun ox-ia-presenter--hidden-in-note (element)
  "Describe ELEMENT if it must be left out of a note, else return nil."
  (pcase (org-element-type element)
    ('link (and (ox-ia-presenter--image-p element) "Image"))
    ('table "Table")
    ((or 'src-block 'example-block 'fixed-width) "Code block")
    ('latex-environment "Display math")
    ('latex-fragment
     (and (ox-ia-presenter--display-math-p element) "Display math"))))

(defun ox-ia-presenter--element-warnings (element)
  "Return a list of warnings about ELEMENT."
  (let* ((type (org-element-type element))
         (within (ox-ia-presenter--block-above element))
         (hidden (and (equal within "note")
                      (ox-ia-presenter--hidden-in-note element)))
         warnings)
    (cl-flet ((warn-about (format &rest args)
                (push (apply #'format format args) warnings)))
      (when hidden
        (warn-about "%s inside a note block is left out; the audience would see it"
                    hidden))
      (when (and within (eq type 'latex-fragment)
                 (not (ox-ia-presenter--display-math-p element))
                 (save-excursion
                   (or (progn (goto-char (org-element-begin element))
                              (looking-back "[[:alnum:]]" (1- (point))))
                       (progn (goto-char (org-element-end element))
                              (and (eq 0 (or (org-element-post-blank element) 0))
                                   (looking-at-p "[[:alnum:]]"))))))
        (warn-about "Math touching a letter or digit may not render: %s"
                    (org-element-property :value element)))
      (when (and within (eq type 'footnote-reference))
        (warn-about "Footnotes are not supported yet; this one is left out"))
      (when (and (equal within "slide") (eq type 'link)
                 (ox-ia-presenter--image-p element)
                 (string= (org-element-property :type element) "file")
                 (not (file-exists-p (org-element-property :path element))))
        (warn-about "Missing image: %s" (org-element-property :path element)))
      (when (and (equal within "slide") (eq type 'paragraph))
        (cl-loop for (key) on (org-export-read-attribute :attr_presenter element)
                 by #'cddr
                 for name = (substring (symbol-name key) 1)
                 unless (member name ox-ia-presenter-image-options)
                 do (warn-about "Unknown image option :%s" name)))
      (when (ox-talk-block-p element "slide")
        (when within
          (warn-about "Slide block inside a %s block; it makes no slide of its own"
                      within))
        (pcase-dolist (`(,name . ,value)
                       (cdr (ox-talk-parse-slide-line
                             (org-element-property :parameters element))))
          (cond
           ((not (member name ox-ia-presenter--slide-options))
            (warn-about "Unknown slide option :%s" name))
           ((and (string= name "layout")
                 (not (member-ignore-case value ox-ia-presenter-layouts)))
            (warn-about "Unknown layout: %s" value))
           ((and (string= name "cells")
                 (not (member value '("yes" "t" "true" "no" "nil" "false"))))
            (warn-about "Option :cells should be yes or no, not %s" value))))))
    (nreverse warnings)))

(defun ox-ia-presenter--logo-warnings ()
  "Return lint findings about the logo of the current buffer."
  (let* ((keyword (cdr (assoc "LOGO" (org-collect-keywords '("LOGO")))))
         (value (if keyword (car (last keyword)) ox-ia-presenter-logo))
         (line (save-excursion
                 (goto-char (point-max))
                 (let ((case-fold-search t))
                   (if (re-search-backward "^[ \t]*#\\+logo:" nil t)
                       (line-number-at-pos) 1))))
         (warn-about (lambda (&rest args) (list line 'warning (apply #'format args)))))
    (pcase-let ((`(,path . ,options) (ox-ia-presenter--parse-logo value)))
      (when path
        (delq nil
              (cons
               (cond
                ((not (let ((case-fold-search t))
                        (string-match-p ox-ia-presenter-image-regexp path)))
                 (funcall warn-about "Logo is not a known type of image: %s" path))
                ((not (or (string-match-p "\\`https?:" path) (file-exists-p path)))
                 (funcall warn-about "Missing logo: %s" path)))
               (mapcar (lambda (o)
                         (unless (member (car o) ox-ia-presenter-image-options)
                           (funcall warn-about "Unknown image option :%s" (car o))))
                       options)))))))

(defun ox-ia-presenter-lint-buffer ()
  "Return the problems in the current Org buffer.
The value is a list of (LINE SEVERITY MESSAGE) in buffer order, where
SEVERITY is `error' if the export must stop, or `warning'."
  (org-with-wide-buffer
   ;; Collected in reverse, like the ones pushed below.
   (let ((found (reverse
                 (append (mapcar (lambda (p) (list (car p) 'error (cdr p)))
                                 (ox-talk-structure-problems))
                         (ox-ia-presenter--logo-warnings)))))
     (org-element-map (org-element-parse-buffer)
         '(special-block paragraph link table src-block example-block fixed-width
                         latex-environment latex-fragment footnote-reference)
       (lambda (element)
         (when (ox-ia-presenter--exported-p element)
           (dolist (warning (ox-ia-presenter--element-warnings element))
             (push (list (line-number-at-pos
                          (or (org-element-post-affiliated element)
                              (org-element-begin element)))
                         'warning warning)
                   found)))))
     (sort (nreverse found) (lambda (a b) (< (car a) (car b)))))))

(defun ox-ia-presenter--show-problems (problems)
  "Show PROBLEMS, from `ox-ia-presenter-lint-buffer', with clickable lines."
  (let* ((source (buffer-file-name (buffer-base-buffer)))
         (name (if source (file-name-nondirectory source) (buffer-name)))
         (directory default-directory)
         (lines (mapcar (pcase-lambda (`(,line ,severity ,text))
                          (format "%s:%d: %s: %s" name line severity text))
                        problems)))
    (if noninteractive
        (mapc (lambda (line) (message "%s" line)) lines)
      (with-current-buffer (get-buffer-create "*iA Presenter lint*")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (setq default-directory directory)
          (insert (string-join lines "\n") "\n")
          (goto-char (point-min))
          (compilation-mode))
        (display-buffer (current-buffer))))))

;;;###autoload
(defun ox-ia-presenter-lint ()
  "Report problems in the current Org buffer's slides and notes."
  (interactive)
  (let ((problems (ox-ia-presenter-lint-buffer)))
    (if problems (ox-ia-presenter--show-problems problems)
      (when-let* ((window (get-buffer-window "*iA Presenter lint*")))
        (quit-window nil window))
      (message "No problems found"))
    problems))

(defun ox-ia-presenter--lint-before-export ()
  "Show any problems.  Signal an error if one of them must stop the export."
  (when-let* ((problems (ox-ia-presenter-lint-buffer)))
    (ox-ia-presenter--show-problems problems)
    (when-let* ((errors (seq-filter (lambda (p) (eq (nth 1 p) 'error)) problems)))
      (user-error "Export stopped: %d broken slide or note block problem(s), \
first on line %d"
                  (length errors) (caar errors)))))

;;; Commands

;;;###autoload
(defun ox-ia-presenter-export-to-buffer
    (&optional async subtreep visible-only body-only ext-plist)
  "Export the current buffer to a buffer of iA Presenter Markdown.
ASYNC, SUBTREEP, VISIBLE-ONLY, BODY-ONLY, and EXT-PLIST are as in
`org-export-to-buffer'."
  (interactive)
  (ox-ia-presenter--lint-before-export)
  (org-export-to-buffer 'ia-presenter "*Org iA Presenter Export*"
    async subtreep visible-only body-only ext-plist
    (lambda () (text-mode))))

;;;###autoload
(defun ox-ia-presenter-export-to-file
    (&optional async subtreep visible-only body-only ext-plist)
  "Export the current buffer to a Markdown file for iA Presenter.
ASYNC, SUBTREEP, VISIBLE-ONLY, BODY-ONLY, and EXT-PLIST are as in
`org-export-to-file'.  Return the file's name."
  (interactive)
  (ox-ia-presenter--lint-before-export)
  (let ((org-export-coding-system 'utf-8-unix))
    (org-export-to-file 'ia-presenter
        (org-export-output-file-name ".md" subtreep)
      async subtreep visible-only body-only ext-plist)))

;;;###autoload
(defun ox-ia-presenter-copy (&optional _async subtreep visible-only body-only ext-plist)
  "Copy the current buffer's iA Presenter Markdown to the clipboard.
Paste it into an open presentation.  Pasting keeps the slides as they
are; the app's Import command starts a new slide at every heading.
Images do not work this way: use `ox-ia-presenter-export-to-document'.
SUBTREEP, VISIBLE-ONLY, BODY-ONLY, and EXT-PLIST are as in
`org-export-as'."
  (interactive)
  (ox-ia-presenter--lint-before-export)
  (kill-new (org-export-as 'ia-presenter subtreep visible-only body-only ext-plist))
  (message "Copied; paste it into iA Presenter"))

;;; Native documents

;; A document is a folder: text.md, info.json (theme and settings), assets/,
;; and a thumbnail that the app makes.  iA does not document this; it was
;; copied from a document saved by version 2.1.7.

(defun ox-ia-presenter--read-state ()
  "Return the saved alist of (DOCUMENT . PLIST)."
  (when (file-readable-p ox-ia-presenter-state-file)
    (with-temp-buffer
      (insert-file-contents ox-ia-presenter-state-file)
      (ignore-errors (read (current-buffer))))))

(defun ox-ia-presenter--write-state (document plist)
  "Record PLIST as the state of DOCUMENT after an export."
  (let ((state (cons (cons document plist)
                     (assoc-delete-all document (ox-ia-presenter--read-state))))
        (coding-system-for-write 'utf-8-unix)
        print-length print-level)
    (make-directory (file-name-directory ox-ia-presenter-state-file) t)
    (with-temp-file ox-ia-presenter-state-file
      (prin1 state (current-buffer))
      (insert "\n"))))

(defun ox-ia-presenter--file-text (file)
  "Return the text of FILE."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8))
      (insert-file-contents file))
    (buffer-string)))

(defun ox-ia-presenter--hash (text)
  "Return a hash of TEXT, ignoring blank space at its end."
  (secure-hash 'sha1 (string-trim-right text) nil nil nil))

(defun ox-ia-presenter--same-file-p (a b)
  "Non-nil if files A and B have the same contents."
  (cl-flet ((bytes (file) (with-temp-buffer
                            (set-buffer-multibyte nil)
                            (insert-file-contents-literally file)
                            (secure-hash 'sha1 (current-buffer)))))
    (and (= (file-attribute-size (file-attributes a))
            (file-attribute-size (file-attributes b)))
         (string= (bytes a) (bytes b)))))

(defun ox-ia-presenter--asset-name (source)
  "Return the name in assets/ for the image file SOURCE, and record it.
The name has no spaces.  It never takes the place of a different image,
whether from this export or added to the document in the app."
  (let ((files (plist-get ox-ia-presenter--document :files)))
    (or (car (rassoc source (cdr files)))
        (let* ((directory (plist-get ox-ia-presenter--document :directory))
               (ours (plist-get ox-ia-presenter--document :ours))
               (file (file-name-nondirectory source))
               (base (replace-regexp-in-string "[^[:alnum:]._-]+" "-"
                                               (file-name-base file)))
               (extension (file-name-extension file t))
               (name (concat base extension))
               (count 1))
          (while (or (assoc name (cdr files))
                     (let ((existing (expand-file-name name directory)))
                       (and (file-exists-p existing)
                            (not (member name ours))
                            (not (ox-ia-presenter--same-file-p existing source)))))
            (setq count (1+ count)
                  name (format "%s-%d%s" base count extension)))
          (push (cons name source) (cdr files))
          name))))

(defun ox-ia-presenter--keep-app-edits (document text-file recorded)
  "Protect text in TEXT-FILE that was not written by the last export.
DOCUMENT is its folder.  RECORDED is the hash saved by that export, or
nil.  If the text differs, ask before going on, then save a copy next to
DOCUMENT."
  (let ((old (ox-ia-presenter--file-text text-file)))
    (unless (equal recorded (ox-ia-presenter--hash old))
      (let ((question
             (if recorded
                 (format "%s was edited in iA Presenter since the last export.  \
Replace its text? (A copy is kept) " (file-name-nondirectory document))
               (format "%s exists, but was not exported from this Emacs.  \
Replace its text? (A copy is kept) " (file-name-nondirectory document)))))
        (when noninteractive (user-error "%s" question))
        (unless (yes-or-no-p question) (user-error "Export cancelled")))
      (let ((copy (format "%s-replaced-%s.md" (file-name-sans-extension document)
                          (format-time-string "%Y%m%d-%H%M%S"))))
        (copy-file text-file copy)
        (message "Kept the replaced text in %s" copy)))))

(defun ox-ia-presenter--write-text (file text)
  "Write TEXT to FILE as UTF-8, with its tabs intact."
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region text nil file nil 'silent)))

(defun ox-ia-presenter--info-json ()
  "Return the contents of info.json for a new document."
  (concat
   (let ((json-encoding-pretty-print t))
     (json-encode
      `(("creatorIdentifier" . "net.ia.presenter")
        ("net.ia.presenter" . (("preset" . ,ox-ia-presenter-preset)
                               ("template" . ,ox-ia-presenter-template)))
        ("transient" . :json-false)
        ("type" . "net.daringfireball.markdown")
        ("version" . 2))))
   "\n"))

(defun ox-ia-presenter--document-name (subtreep)
  "Return the absolute name of the document to export to.
SUBTREEP is as in `org-export-output-file-name'."
  (let ((name (org-export-output-file-name ".iapresenter" subtreep)))
    (directory-file-name
     (if ox-ia-presenter-document-directory
         (expand-file-name (file-name-nondirectory name)
                           ox-ia-presenter-document-directory)
       (expand-file-name name)))))

;;;###autoload
(defun ox-ia-presenter-export-to-document
    (&optional _async subtreep visible-only body-only ext-plist)
  "Export the current buffer to an iA Presenter document, images included.
Exporting again replaces only the text and the images that came from
Org.  The theme and settings chosen in the app, and images added there,
stay.  If the text was edited in the app, ask first and keep a copy.

SUBTREEP, VISIBLE-ONLY, BODY-ONLY, and EXT-PLIST are as in
`org-export-as'.  Return the document's name."
  (interactive)
  (ox-ia-presenter--lint-before-export)
  (let* ((document (ox-ia-presenter--document-name subtreep))
         (assets (expand-file-name "assets" document))
         (text-file (expand-file-name "text.md" document))
         (info-file (expand-file-name "info.json" document))
         (state (cdr (assoc document (ox-ia-presenter--read-state))))
         (ours (plist-get state :assets))
         (files (list 'files))
         (text (let ((ox-ia-presenter--document
                      (list :directory assets :ours ours :files files)))
                 (org-export-as 'ia-presenter subtreep visible-only
                                body-only ext-plist))))
    (when (and (file-exists-p document) (not (file-directory-p document)))
      (user-error "%s is a single file, not a folder; move it away first" document))
    ;; Ask before anything is changed.
    (when (and (file-exists-p text-file)
               (not (string= (ox-ia-presenter--hash text)
                             (ox-ia-presenter--hash
                              (ox-ia-presenter--file-text text-file)))))
      (ox-ia-presenter--keep-app-edits document text-file (plist-get state :hash)))
    (make-directory assets t)
    (pcase-dolist (`(,name . ,source) (cdr files))
      (let ((target (expand-file-name name assets)))
        (unless (and (file-exists-p target)
                     (ox-ia-presenter--same-file-p source target))
          (copy-file source target t))))
    (unless (file-exists-p info-file)
      (ox-ia-presenter--write-text info-file (ox-ia-presenter--info-json)))
    (ox-ia-presenter--write-text text-file text)
    ;; Images from an earlier export that are gone from the Org file, unless
    ;; the app's settings use them, as for a logo.
    (let ((settings (ox-ia-presenter--file-text info-file)))
      (dolist (name ours)
        (unless (or (assoc name (cdr files))
                    (string-search name settings))
          (let ((old (expand-file-name name assets)))
            (when (file-exists-p old) (delete-file old))))))
    (ox-ia-presenter--write-state
     document (list :hash (ox-ia-presenter--hash text)
                    :assets (mapcar #'car (cdr files))))
    (message "Wrote %s" document)
    document))

;;;###autoload
(defun ox-ia-presenter-export-and-open
    (&optional async subtreep visible-only body-only ext-plist)
  "Export to an iA Presenter document and open it in the app.
The arguments are as in `ox-ia-presenter-export-to-document'."
  (interactive)
  (let ((document (ox-ia-presenter-export-to-document
                   async subtreep visible-only body-only ext-plist)))
    (unless (eq 0 (call-process "open" nil nil nil
                                "-a" ox-ia-presenter-application document))
      (user-error "Could not open %s in %s" document ox-ia-presenter-application))
    document))

(provide 'ox-ia-presenter)
;;; ox-ia-presenter.el ends here
