;;; strip-url-tracking.el --- Strip tracking parameters from URLs -*- lexical-binding: t; -*-

;;; Commentary:

;; Commands for removing common tracking query parameters (utm_*, fbclid,
;; gclid, ...) from URLs at point, read from the minibuffer, or found in
;; a region.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'thingatpt)

(defconst strip-url-tracking-params
  '("utm_source" "utm_medium" "utm_campaign" "utm_term" "utm_content"
    "utm_id" "fbclid" "gclid" "gad_source" "mc_cid" "mc_eid"
    "_ga" "_gl" "msclkid" "twclid")
  "Query parameters removed by `strip-url-tracking'.")

(defun strip-url-tracking (url)
  "Strip common tracking parameters from URL."
  (if (string-match "\\`\\([^?#]*\\)\\?\\([^#]*\\)\\(#.*\\)?\\'" url)
      (let* ((base (match-string 1 url))
             (qs   (match-string 2 url))
             (frag (or (match-string 3 url) ""))
             (kept (seq-remove
                    (lambda (p)
                      (member (car (split-string p "="))
                              strip-url-tracking-params))
                    (split-string qs "&" t))))
        (concat base (and kept (concat "?" (string-join kept "&"))) frag))
    url))

(defun strip-url-tracking-at-point ()
  "Strip tracking params from URL at point or read from minibuffer."
  (interactive)
  (let* ((url (or (thing-at-point 'url t) (read-string "URL: ")))
         (clean (strip-url-tracking url)))
    (kill-new clean)
    (message "Clean URL: %s" clean)))

(defun strip-url-tracking-region (beg end)
  "Strip tracking params from all URLs in region BEG to END."
  (interactive "r")
  (save-excursion
    (save-restriction
      (narrow-to-region beg end)
      (goto-char (point-min))
      (while (re-search-forward "https?://[^[:space:]\"<>]+" nil t)
        (let ((clean (save-match-data
                       (strip-url-tracking (match-string 0)))))
          (replace-match clean t t))))))

(provide 'strip-url-tracking)
;;; strip-url-tracking.el ends here
