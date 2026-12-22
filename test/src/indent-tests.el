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

(defmacro indent-tests--with-hidden (noise &rest body)
  "Run BODY in a window with a buffer whose middle part can be hidden.
The buffer is \"head\", 20 lines of 50 characters that start with
two spaces, and \"tail\".  The part to hide is from 5 to 1005, that is
from the end of the first line to the end of the last of the 20 lines.
If NOISE is a number, the `face' property changes every NOISE
characters."
  (declare (indent 1) (debug t))
  `(save-window-excursion
     (with-temp-buffer
       (insert "head\n")
       (dotimes (_ 20)
         (insert "  " (make-string 47 ?x) "\n"))
       (insert "tail\n")
       (when ,noise
         (let ((pos 1) (bold t))
           (while (< pos (point-max))
             (put-text-property pos (min (point-max) (+ pos ,noise))
                                'face (if bold 'bold 'italic))
             (setq pos (+ pos ,noise)
                   bold (not bold)))))
       (setq-local truncate-lines t)
       (set-window-buffer nil (current-buffer))
       ,@body)))

(put 'indent-tests-category 'invisible t)

(defconst indent-tests--hidden-kinds
  `((text-t
     ,(lambda (beg end) (put-text-property beg end 'invisible t))
     t t)
    (text-any-value
     ,(lambda (beg end) (put-text-property beg end 'invisible 'foo))
     t t)
    (text-in-spec
     ,(lambda (beg end)
        (setq buffer-invisibility-spec '(bar foo))
        (put-text-property beg end 'invisible 'foo))
     t t)
    (text-list-value
     ,(lambda (beg end)
        (setq buffer-invisibility-spec '(bar foo))
        (put-text-property beg end 'invisible '(baz foo)))
     t t)
    (text-ellipsis
     ,(lambda (beg end)
        (setq buffer-invisibility-spec '(bar (foo . t)))
        (put-text-property beg end 'invisible 'foo))
     t nil)
    (text-not-in-spec
     ,(lambda (beg end)
        (setq buffer-invisibility-spec '(bar (foo . t)))
        (put-text-property beg end 'invisible 'baz))
     nil nil)
    (text-category
     ,(lambda (beg end)
        (put-text-property beg end 'category 'indent-tests-category))
     t t)
    (text-alias
     ,(lambda (beg end)
        (setq-local char-property-alias-alist
                    '((invisible indent-tests-alias)))
        (put-text-property beg end 'indent-tests-alias t))
     t t)
    (text-default
     ,(lambda (beg end)
        (put-text-property (point-min) beg 'invisible nil)
        (put-text-property end (point-max) 'invisible nil)
        (setq-local default-text-properties '(invisible t)))
     t t)
    (text-two-values
     ,(lambda (beg end)
        (put-text-property beg 480 'invisible 'foo)
        (put-text-property 480 end 'invisible 'bar))
     t t)
    (overlay
     ,(lambda (beg end) (overlay-put (make-overlay beg end) 'invisible t))
     t t)
    (overlay-category
     ,(lambda (beg end)
        (overlay-put (make-overlay beg end) 'category
                     'indent-tests-category))
     t t)
    (overlay-two-values
     ,(lambda (beg end)
        (overlay-put (make-overlay beg 480) 'invisible 'foo)
        (overlay-put (make-overlay 480 end) 'invisible 'bar))
     t t)
    (overlay-priority
     ,(lambda (beg end)
        (setq buffer-invisibility-spec '(foo))
        (overlay-put (make-overlay beg end) 'invisible 'foo)
        (let ((ov (make-overlay beg end)))
          (overlay-put ov 'invisible 'baz)
          (overlay-put ov 'priority 10)))
     nil nil)
    (overlay-nil-over-text
     ,(lambda (beg end)
        (put-text-property beg end 'invisible t)
        (overlay-put (make-overlay beg end) 'invisible nil))
     t t)
    (overlay-this-window
     ,(lambda (beg end)
        (let ((ov (make-overlay beg end)))
          (overlay-put ov 'invisible t)
          (overlay-put ov 'window (selected-window))))
     t t)
    ;; The functions that count columns look at all overlays.
    (overlay-other-window
     ,(lambda (beg end)
        (let ((ov (make-overlay beg end)))
          (overlay-put ov 'invisible t)
          (overlay-put ov 'window (minibuffer-window))))
     nil t))
  "Ways to hide text, as a list of (NAME FUNCTION MOTION COLUMN).
FUNCTION hides the text between its two arguments.  MOTION is
non-nil if functions that are given a window skip the text, COLUMN
if those that count columns do.")

(ert-deftest indent-tests-hidden-text ()
  "Test motion and column functions across hidden text.
The text has the `invisible' property from a text property or an
overlay, directly or indirectly, with the values and the forms of
`buffer-invisibility-spec' that hide text, show an ellipsis, or leave
the text visible."
  (dolist (noise '(nil 7 150))
    (pcase-dolist (`(,name ,hide ,motion ,column) indent-tests--hidden-kinds)
      (ert-info ((format "%s, noise %s" name noise))
        (indent-tests--with-hidden noise
          (funcall hide 5 1005)
          (goto-char 1)
          (should (= (vertical-motion 1) 1))
          (should (= (point) (if motion 1006 6)))
          (goto-char 1006)
          (should (= (vertical-motion -1) -1))
          (should (= (point) (if motion 1 956)))
          (goto-char 1)
          (should (= (move-to-column 10) 4))
          (should (= (point) (if column 1005 5)))
          (goto-char 1005)
          (should (= (current-column) (if column 4 49)))
          (goto-char 6)
          (should (= (current-indentation) (if column 0 2)))
          (let ((pos (compute-motion 1 '(0 . 0) (point-max) '(0 . 1)
                                     80 nil (selected-window))))
            (should (equal (take 3 pos) (if motion '(1006 0 1) '(6 0 1)))))
          ;; The end of the scan is inside the hidden text.
          (let ((pos (compute-motion 1 '(0 . 0) 500 '(1000 . 1000)
                                     80 nil (selected-window))))
            (should (equal (take 3 pos)
                           (if motion '(500 4 0) '(500 44 10))))))))))

(ert-deftest indent-tests-vertical-motion-hidden-lines ()
  "Test `vertical-motion' up and down across hidden lines.
The buffer has 30 lines \"line00\" to \"line29\"; line N starts at
1 + 7N.  The expected positions are those of batch mode; an
interactive session moves differently where the accessible text
starts with hidden lines."
  (skip-unless noninteractive)
  (pcase-dolist
      (`(,name ,hide . ,expected)
       `((text
          ,(lambda () (put-text-property 36 106 'invisible t))
          (-1 29) (-2 22) (0 36) (1 113) (1 36) (2 113) (-19 1))
         (overlay
          ,(lambda () (overlay-put (make-overlay 36 106) 'invisible t))
          (-1 29) (-2 22) (0 36) (1 113) (1 36) (2 113) (-19 1))
         (ellipsis
          ,(lambda ()
             (setq buffer-invisibility-spec '((foo . t)))
             (put-text-property 36 106 'invisible 'foo))
          (-1 29) (-2 22) (0 36) (1 113) (1 36) (2 113) (-19 1))
         (text-then-overlay
          ,(lambda ()
             (put-text-property 36 71 'invisible t)
             (overlay-put (make-overlay 71 106) 'invisible t))
          (-1 29) (-2 22) (0 36) (1 113) (1 36) (2 113) (-19 1))
         (overlay-inside
          ,(lambda ()
             (put-text-property 36 106 'invisible t)
             (overlay-put (make-overlay 50 92) 'face 'bold)
             (overlay-put (make-overlay 64 64) 'before-string "<<"))
          (-1 29) (-2 22) (0 36) (1 113) (1 36) (2 113) (-19 1))
         (ends-inside-line
          ,(lambda () (put-text-property 36 108 'invisible t))
          (-1 29) (-2 22) (0 36) (1 113) (1 36) (2 113) (-19 1))
         (starts-inside-line
          ,(lambda () (put-text-property 34 106 'invisible t))
          (-1 22) (-2 15) (0 29) (1 113) (1 113) (2 120) (-18 1))
         (from-beginning-of-buffer
          ,(lambda () (put-text-property 1 106 'invisible t))
          (0 1) (0 1) (0 1) (1 113) (1 113) (2 120) (-14 1))
         (two-folds
          ,(lambda ()
             (put-text-property 36 71 'invisible t)
             (put-text-property 78 106 'invisible t))
          (-1 36) (-2 29) (0 78) (1 78) (1 36) (2 78) (-20 1))
         (narrowed
          ,(lambda ()
             (put-text-property 36 106 'invisible t)
             (narrow-to-region 50 211))
          (0 50) (0 50) (0 50) (1 113) (1 113) (2 120) (-14 50))
         (selective-display
          ,(lambda ()
             (put-text-property 36 106 'invisible t)
             (goto-char 113)
             (insert "    ")
             (goto-char 120)
             (insert "    ")
             (setq selective-display 2))
          (-1 29) (-2 22) (0 36) (1 128) (1 36) (2 128) (-17 1))))
    (dolist (noise '(nil t))
      (ert-info ((format "%s, noise %s" name noise))
        (save-window-excursion
          (with-temp-buffer
            (dotimes (i 30)
              (insert (format "line%02d\n" i)))
            (when noise
              (let ((pos 1))
                (while (< pos (point-max))
                  (put-text-property pos (min (point-max) (+ pos 3))
                                     'face 'bold)
                  (setq pos (+ pos 6)))))
            (funcall hide)
            (setq-local truncate-lines t)
            (set-window-buffer nil (current-buffer))
            (should
             (equal (mapcar (lambda (from-lines)
                              (goto-char (car from-lines))
                              (list (vertical-motion (cdr from-lines))
                                    (point)))
                            '((110 . -1) (110 . -2) (110 . 0) (75 . 1)
                              (30 . 1) (30 . 2) (210 . -30)))
                    expected))))))))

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

(defun indent-tests--min-time (function)
  "Return the shortest of five timings of a call of FUNCTION, in seconds."
  (let ((best most-positive-fixnum))
    (dotimes (_ 5)
      (let ((start (float-time)))
        (funcall function)
        (setq best (min best (- (float-time) start)))))
    best))

(ert-deftest indent-tests-hidden-text-cost ()
  "Test that crossing hidden text does not depend on its other properties.
The hidden text changes `face' on every line.  Crossing it must not
take much longer than a search for the end of the `invisible' property."
  :tags '(:expensive-test)
  (save-window-excursion
    (with-temp-buffer
      (insert "head\n")
      (dotimes (i 20000)
        (insert (propertize (concat "  " (make-string 47 ?x) "\n")
                            'face (if (= (% i 2) 0) 'bold 'italic))))
      (insert "tail\n")
      (let ((end (- (point-max) 6)))
        (put-text-property 5 end 'invisible t)
        (setq-local truncate-lines t)
        (set-window-buffer nil (current-buffer))
        (let ((forward (indent-tests--min-time
                        (lambda ()
                          (next-single-property-change 5 'invisible))))
              (backward (indent-tests--min-time
                         (lambda ()
                           (previous-single-property-change
                            end 'invisible)))))
          (should (< (indent-tests--min-time
                      (lambda () (goto-char 1) (vertical-motion 1)))
                     (* 4 forward)))
          (should (< (indent-tests--min-time
                      (lambda () (goto-char 1) (move-to-column 10)))
                     (* 4 forward)))
          ;; An interactive session moves up with the display code,
          ;; which this limit does not fit.
          (when noninteractive
            (should (< (indent-tests--min-time
                        (lambda ()
                          (goto-char (1+ end)) (vertical-motion -1)))
                       (* 6 backward)))))))))

(ert-deftest indent-tests-hidden-lines-cost ()
  "Test that moving up across hidden lines does not depend on their number."
  :tags '(:expensive-test)
  (let ((times
         (mapcar
          (lambda (nlines)
            (save-window-excursion
              (with-temp-buffer
                (insert "head\n")
                (dotimes (_ nlines)
                  (insert "  xxx\n"))
                (insert "tail\n")
                (put-text-property 5 (- (point-max) 6) 'invisible t)
                (setq-local truncate-lines t)
                (set-window-buffer nil (current-buffer))
                (let ((tail (- (point-max) 5)))
                  (indent-tests--min-time
                   (lambda ()
                     (dotimes (_ 100)
                       (goto-char tail)
                       (vertical-motion -1))))))))
          '(1000 100000))))
    (should (< (cadr times) (* 20 (car times))))))

(ert-deftest indent-tests-composition-over-boundary ()
  "Invisible text is recognized after a composition.
The composition spans the position where the scan would next look for
invisible text."
  (dolist (compose '(nil t))
    (with-temp-buffer
      (setq-local truncate-lines t)
      ;; Because of the face, the next check is due 100 characters ahead.
      (insert (make-string 99 ?x) (if compose "abc" "a") (make-string 20 ?y)
              (make-string 20 ?h) "END\n")
      (when compose
        (compose-region 100 103 ?a))
      (put-text-property 10 20 'face 'bold)
      (let ((end (- (point-max) 4)))
        (put-text-property (- end 20) end 'invisible t)
        (set-window-buffer (selected-window) (current-buffer))
        (goto-char end)
        (should (= (current-column) 120))
        (goto-char 1)
        (should (= (move-to-column 122) 122))
        (should (= (point) (+ end 2)))
        (should (= (nth 1 (compute-motion 1 '(0 . 0) end '(1000 . 0)
                                          1000 nil (selected-window)))
                   120))))))

(ert-deftest indent-tests-current-column-after-display-change ()
  "`current-column' follows the variables that change the display."
  (with-temp-buffer
    (insert "\tx")
    (should (= (current-column) 9))
    (setq tab-width 4)
    (should (= (current-column) 5)))
  (with-temp-buffer
    (insert "\1x")
    (should (= (current-column) 3))
    (setq ctl-arrow nil)
    (should (= (current-column) 5)))
  (with-temp-buffer
    (let ((table (make-display-table)))
      (insert "ax")
      (should (= (current-column) 2))
      (aset table ?a (vector ?1 ?2 ?3))
      (setq buffer-display-table table)
      (should (= (current-column) 4))))
  (with-temp-buffer
    (insert (propertize "abc" 'invisible 'foo) "x")
    (setq buffer-invisibility-spec '(foo))
    (should (= (current-column) 1))
    (setq buffer-invisibility-spec nil)
    (should (= (current-column) 4))
    (setq buffer-invisibility-spec (list 'bar 'foo))
    (should (= (current-column) 1))
    (remove-from-invisibility-spec 'foo)
    (should (= (current-column) 4)))
  (with-temp-buffer
    (insert "abcx")
    (should (= (current-column) 4))
    (let ((overlay (make-overlay 1 4)))
      (overlay-put overlay 'invisible t)
      (should (= (current-column) 1))
      (delete-overlay overlay)
      (should (= (current-column) 4)))))

(ert-deftest indent-tests-move-to-column-narrowed-display ()
  "Check `move-to-column' when a display property crosses `point-max'."
  (dolist (overlay '(nil t))
    (with-temp-buffer
      (insert "abcdefghij\nxyz\n")
      (if overlay
          (overlay-put (make-overlay 3 9) 'display "X")
        (put-text-property 3 9 'display "X"))
      (narrow-to-region 1 6)
      (goto-char (point-min))
      (should (= (move-to-column 20) 3))
      (should (= (point) (point-max))))))

;;; indent-tests.el ends here
