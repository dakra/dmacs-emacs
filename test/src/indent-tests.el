;;; indent-tests.el --- tests for src/indent.c  -*- lexical-binding:t -*-

;; Copyright (C) 2020-2026 Free Software Foundation, Inc.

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

(ert-deftest indent-tests-move-to-column-invis-1tab ()
  "Test `move-to-column' when a TAB is followed by invisible text."
  (should
   (string=
    (with-temp-buffer
      (insert "\tLine starting with INVISIBLE text after TAB\n")
      (add-text-properties 2 21 '(invisible t))
      (goto-char (point-min))
      (move-to-column 7 t)
      (buffer-substring-no-properties 1 8))
    "       ")))

(ert-deftest indent-tests-move-to-column-invis-2tabs ()
  "Test `move-to-column' when 2 TABs are followed by invisible text."
  (should
   (string=
    (with-temp-buffer
      (insert "\t\tLine starting with INVISIBLE text after TAB\n")
      (add-text-properties 3 22 '(invisible t))
      (goto-char (point-min))
      (move-to-column 12 t)
      (buffer-substring-no-properties 1 11))
    "\t    \tLine")))

(ert-deftest indent-tests-move-to-column-invis-between-tabs ()
  "Test `move-to-column' when 2 TABs are mixed with invisible text."
  (should
   (string=
    (with-temp-buffer
      (insert "\txxx\tLine starting with INVISIBLE text after TAB\n")
      (add-text-properties 6 25 '(invisible t))
      (add-text-properties 2 5 '(invisible t))
      (goto-char (point-min))
      (move-to-column 12 t)
      (buffer-substring-no-properties 1 14))
    "\txxx    \tLine")))

(ert-deftest indent-tests-vertical-motion-truncated-long-line ()
  ;; Batch mode uses vmotion rather than the display iterator.
  (skip-when noninteractive)
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (setq-local truncate-lines t
                  long-line-threshold 1000)
      (insert "first\n" (make-string 60000 ?x) "\nlast")
      (redisplay t)
      (should (long-line-optimizations-p))
      (dolist (count '(1 2 4))
        (goto-char (point-max))
        (should (= (vertical-motion (- count)) (- (min count 2))))
        (should (= (line-number-at-pos) (max 1 (- 3 count))))
        (should (bolp))))))

(defvar hs-display-lines-hidden)
(declare-function hs-hide-all "hideshow" ())

(ert-deftest indent-tests-dont-delete-invis-text ()
  ;; For bug#79850 and bug#82222.
  (with-temp-buffer
    (let ((buffer-str "(defun test ()\n  (interactive)\n  (do not delete))\n"))
      (insert buffer-str)
      (emacs-lisp-mode)
      (hs-minor-mode)
      (setq hs-display-lines-hidden t)
      (hs-hide-all)
      (goto-char (point-min))
      (indent-sexp)
      (should
       (string=
        (buffer-substring-no-properties (point-min) (point-max))
        buffer-str)))))

(ert-deftest indent-tests-composition-in-hidden-text ()
  "Test that a composition in hidden text does not change columns after it."
  (dolist (noise '(nil t))
    (let (reference)
      (dolist (offset '(nil 50 98 100 150 200))
        (save-window-excursion
          (with-temp-buffer
            (insert "ab" (make-string 300 ?h) "WXYZ and more text\n")
            (put-text-property 3 303 'invisible t)
            (when noise
              (let ((pos 3))
                (while (< pos 303)
                  (put-text-property pos (+ pos 5) 'face 'bold)
                  (setq pos (+ pos 10)))))
            (when offset
              (compose-region (+ 3 offset) (+ 6 offset)))
            (setq-local truncate-lines t)
            (set-window-buffer nil (current-buffer))
            (let ((results
                   (list (progn (goto-char 1)
                                (list (move-to-column 4) (point)))
                         (progn (goto-char 306)
                                (current-column))
                         (take 3 (compute-motion 1 '(0 . 0) (point-max)
                                                 '(6 . 0) 80 nil
                                                 (selected-window))))))
              (if offset
                  (ert-info ((format "noise %s, composition at %d"
                                     noise offset))
                    (should (equal results reference)))
                (should (equal results '((4 305) 5 (307 6 0))))
                (setq reference results)))))))))

(ert-deftest indent-tests-automatic-composition-and-hidden-text ()
  "Test motion across hidden text near automatic compositions.
A composition that is pending or found in the text before the end of
hidden text must not have an effect on the text after it."
  (save-window-excursion
    ;; A truncated line with a composition beyond the window's width,
    ;; then a line whose hidden end is followed by a visible newline.
    (with-temp-buffer
      (setq-local truncate-lines t)
      (insert (make-string 100 ?x) "a\u0308\u0301" (make-string 20 ?y) "\n"
              "bbbb")
      (let ((beg (point)))
        (insert "hid\nden\nhid")
        (put-text-property beg (point) 'invisible t))
      (insert "\ncccc\ndddd\n")
      (set-window-buffer nil (current-buffer))
      (dolist (start '(1 102))
        (ert-info ((format "From %d" start))
          (should (equal (mapcar (lambda (n)
                                   (goto-char start)
                                   (vertical-motion n)
                                   (point))
                                 '(1 2 3))
                         '(125 141 146))))))
    ;; Hidden text with combining marks after its first 101 characters
    ;; and a multibyte character after its first 201.  The columns
    ;; after it are those of the same line without the hidden text.
    (let ((before "v")
          (hidden (concat (make-string 101 ?h) "\u0308\u0301"
                          (make-string 98 ?h) "\u00E9"
                          (make-string 131 ?h)))
          (after (concat (make-string 48 ?v) "\u0937\u4E2Dv\u0308\u0301vvvv"))
          columns)
      (dolist (hide '(nil t))
        (with-temp-buffer
          (insert before)
          (when hide
            (insert (propertize hidden 'invisible t))
            (dolist (beg '(20 120 220))
              (put-text-property beg (+ beg 10) 'face 'bold)))
          (let ((start (point)))
            (insert after)
            (set-window-buffer nil (current-buffer))
            (when hide
              (goto-char 3)
              (should (equal (list (vertical-motion 1) (point))
                             (list 0 (point-max)))))
            (push (list (mapcar (lambda (offset)
                                  (goto-char (+ start offset))
                                  (current-column))
                                '(0 1 47 48 49 50 51 52 53 57))
                        (mapcar (lambda (column)
                                  (goto-char 1)
                                  (list (move-to-column column)
                                        (- (point) start)))
                                '(1 2 48 49 50 51 52 53 54 60)))
                  columns))))
      (should (equal (car columns) (cadr columns))))))

;;; indent-tests.el ends here
