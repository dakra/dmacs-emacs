;;; org-tests.el --- tests for org/org.el  -*- lexical-binding:t -*-

;; Copyright (C) 2018-2026 Free Software Foundation, Inc.

;; Maintainer: emacs-devel@gnu.org

;; This file is part of GNU Emacs.

;; GNU Emacs is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; GNU Emacs is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with GNU Emacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;;; Code:

(require 'cl-lib)
(require 'org)

(ert-deftest org-package-version ()
  "Test Version: header is present and correct.
Ref <https://debbugs.gnu.org/30310>."
  (should (require 'org-version nil t))
  (should (equal (version-to-list (org-release))
                 (cdr (assq 'org package--builtin-versions)))))

(ert-deftest org-tests-fold-at-beginning-of-buffer ()
  "Delete the visible line of a fold at the beginning of the buffer.
This must not signal an error, which would remove all functions from
`after-change-functions'."
  (dolist (text '("* Heading\nhidden\n* Two\n"
                  "* Heading\n** Sub\nhidden\n* Two\n"
                  ":PROPERTIES:\n:ID: hidden\n:END:\ntext\n"
                  "#+begin_src c\nint hidden;\n#+end_src\ntext\n"))
    (ert-info (text :prefix "Text: ")
      (with-temp-buffer
        (insert text)
        (org-mode)
        (goto-char (point-min))
        (org-cycle)
        (should (org-invisible-p (line-end-position)))
        (let ((functions after-change-functions)
              (this-command 'delete-region))
          (delete-region (point) (line-end-position))
          (should (equal after-change-functions functions)))
        (run-hooks 'post-command-hook)
        (search-forward "hidden")
        (should-not (org-invisible-p (1- (point))))))))

(ert-deftest org-tests-map-region-from-inside-stars ()
  "Map over a region that starts inside the stars of a heading."
  (let ((buffer (generate-new-buffer "org-tests"))
        (parse-to (symbol-function 'org-element--parse-to))
        (calls 0))
    (unwind-protect
        (with-current-buffer buffer
          (insert "** One\n** Two\n** Three\n")
          (org-mode)
          (transient-mark-mode 1)
          (push-mark (1+ (point-min)) t t)
          (cl-letf (((symbol-function 'org-element--parse-to)
                     (lambda (&rest args)
                       (when (> (incf calls) 1000)
                         (error "Endless loop"))
                       (apply parse-to args))))
            (should (equal (org-map-entries #'point nil 'region) '(8 15)))))
      (kill-buffer buffer))))

;; This test does not return when it fails.
(ert-deftest org-tests-list-struct-limit-past-end ()
  "Parse a list with a limit after the end of the buffer."
  (pcase-dolist (`(,text . ,end) '(("- z" . 4) ("- z\n" . 5) ("- z\n\n" . 5)))
    (ert-info (text :prefix "Text: ")
      (with-temp-buffer
        (insert text)
        (org-mode)
        (goto-char (point-min))
        (should (equal (mapcar (lambda (item) (nth 6 item))
                               (org-element--list-struct 10))
                       (list end)))))))

(ert-deftest org-tests-type-after-moving-paragraph ()
  "Insert text at the end of the buffer after moving a paragraph.
The parsed elements must end where the buffer does."
  (with-temp-buffer
    (insert "a\n\nlonger text\n- i\n")
    (org-mode)
    (goto-char (point-max))
    (org-element-at-point)
    (goto-char (point-min))
    (org-metadown)
    (goto-char (point-max))
    (insert "x")
    (let ((cache-put (symbol-function 'org-element--cache-put))
          (calls 0))
      (cl-letf (((symbol-function 'org-element--cache-put)
                 (lambda (&rest args)
                   (when (> (incf calls) 1000)
                     (error "Endless loop"))
                   (apply cache-put args))))
        (let ((element (org-element-at-point)))
          (should (eq (org-element-type element) 'paragraph))
          (while element
            (should (= (org-element-end element) (point-max)))
            (setq element (org-element-parent element))))))))

;;; org-tests.el ends here
