;;; textprop-tests.el --- Test suite for text properties. -*- lexical-binding: t -*-

;; Copyright (C) 2015-2026 Free Software Foundation, Inc.

;; Author: Wolfgang Jenkner <wjenkner@inode.at>
;; Keywords: internal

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

;;; Code:

(require 'ert)

(ert-deftest textprop-tests-format ()
  "Test `format' with text properties."
  ;; See Bug#21351.
  (should (equal-including-properties
           (format #("mouse-1, RET: %s -- w: copy %s"
                     12 20 (face minibuffer-prompt)
                     21 30 (face minibuffer-prompt))
                   "visit" "link")
           #("mouse-1, RET: visit -- w: copy link"
             12 23 (face minibuffer-prompt)
             24 35 (face minibuffer-prompt)))))

(ert-deftest textprop-tests-font-lock--remove-face-from-text-property ()
  "Test `font-lock--remove-face-from-text-property'."
  (let* ((string "foobar")
	 (stack (list string))
	 (faces '(bold (:foreground "red") underline)))
    ;; Build each string in `stack' by adding a face to the previous
    ;; string.
    (let ((faces (reverse faces)))
      (push (copy-sequence (car stack)) stack)
      (put-text-property 0 3 'font-lock-face (pop faces) (car stack))
      (push (copy-sequence (car stack)) stack)
      (put-text-property 3 6 'font-lock-face (pop faces) (car stack))
      (push (copy-sequence (car stack)) stack)
      (font-lock-prepend-text-property 2 5
				       'font-lock-face (pop faces) (car stack)))
    ;; Check that removing the corresponding face from each string
    ;; yields the previous string in `stack'.
    (while faces
      ;; (message "%S" (car stack))
      (should (equal-including-properties
	       (progn
		 (font-lock--remove-face-from-text-property 0 6
							    'font-lock-face
							    (pop faces)
							    (car stack))
		 (pop stack))
	       (car stack))))
    ;; Sanity check.
    ;; (message "%S" (car stack))
    (should (and (equal-including-properties (pop stack) string)
		 (null stack)))))

(ert-deftest textprop-interval-immutability ()
  "Test modification of text with properties affecting mutability."
  (let ((template (concat
                   (propertize "12345" 'inhibit-read-only t) ; 1-5
                   (propertize "67890" 'read-only 'abcdefg)  ; 6-10
                   (propertize "ABCDE" 'inhibit-read-only t) ; 11-15
                   (propertize "FGHIJ" 'inhibit-read-only 'yes) ; 16-20
                   "KLMNO" ; 21-25
                   (propertize "PQRST" 'inhibit-read-only 't) ; 26-30
                   (propertize "UVWXYZ" 'read-only 'not-suppressed)))
        inhibit-read-only)
    (with-temp-buffer
      (insert template)
      (setq buffer-read-only t)
      ;; Delete an entire inhibit-read-only region.
      (progn (should (equal (delete-and-extract-region 1 6)
                            "12345"))
             (let ((inhibit-read-only t)) (erase-buffer)
                  (insert template)))
      ;; Delete multiple characters inside an inhibit-read-only section.
      (progn (should (equal (delete-and-extract-region 2 5)
                            "234"))
             (let ((inhibit-read-only t)) (erase-buffer)
                  (insert template)))
      ;; Attempt to delete characters across both an inhibit-read-only
      ;; and a read only region.
      (setq buffer-read-only nil)
      (should-error (delete-and-extract-region 4 7))
      (setq inhibit-read-only '(abcdefg))
      ;; Attempt the same, but with the read-only property of the second
      ;; section suppressed.
      (progn (should (equal (delete-and-extract-region 4 7) "456"))
             (let ((inhibit-read-only t)) (erase-buffer)
                  (insert template)))
      (setq buffer-read-only t)
      ;; Delete text across the suppressed read-only region and two
      ;; other inhibit-read-only regions each with distinct intervals.
      (progn (should (equal (delete-and-extract-region 7 17)
                            "7890ABCDEF"))
             (let ((inhibit-read-only t)) (erase-buffer)
                  (insert template)))
      (setq inhibit-read-only nil)
      ;; Attempt to delete text spanning two inhibit-read-only sections
      ;; separated by immutable text.
      (should-error (delete-and-extract-region 17 27))
      (setq inhibit-read-only '(abcdefg))
      ;; Attempt to delete text from the start of an inhibit-read-only
      ;; section extending into protected text exempt from
      ;; `inhibit-read-only''s influence towards the end of the buffer.
      (should-error (delete-and-extract-region 26 37)))))

(ert-deftest text-prop-limit-tests ()
  "Check that invali LIMIT arguments are detected."
  (with-temp-buffer
    (insert (make-string 100 ?x))
    (narrow-to-region 10 (point-max))
    (should-error
     (previous-single-char-property-change (point) 'foo nil 1))
    (should-error
     (previous-single-char-property-change (point) 'foo nil -1))
    (goto-char (point-min))
    (should-error
     (next-single-char-property-change (point) 'foo nil -1))))

(defun textprop-tests--single-changes (prop &optional object)
  "Return the positions where PROP changes in OBJECT, in both directions.
The value is a list of two lists: the positions that
`next-single-char-property-change' visits from the start of
OBJECT, and those that `previous-single-char-property-change'
visits from its end."
  (let* ((string (stringp object))
         (beg (cond (string 0)
                    (object (with-current-buffer object (point-min)))
                    (t (point-min))))
         (end (cond (string (length object))
                    (object (with-current-buffer object (point-max)))
                    (t (point-max))))
         (pos beg) next prev)
    (while (< pos end)
      (setq pos (next-single-char-property-change pos prop object))
      (push pos next))
    (while (> pos beg)
      (setq pos (previous-single-char-property-change pos prop object))
      (push pos prev))
    (list (nreverse next) (nreverse prev))))

(defmacro textprop-tests--with-noise (&rest body)
  "Run BODY in a buffer of 200 characters whose `face' changes often."
  (declare (indent 0) (debug t))
  `(with-temp-buffer
     (insert (make-string 200 ?x))
     (let ((pos 1))
       (while (< pos 200)
         (put-text-property pos (+ pos 2) 'face 'bold)
         (put-text-property (+ pos 2) (+ pos 3) 'textprop-tests-noise pos)
         (setq pos (+ pos 5))))
     ,@body))

(ert-deftest textprop-tests-single-char-property-change-text ()
  "Test the single property scans with text properties."
  (textprop-tests--with-noise
    (put-text-property 20 60 'foo 'a)
    (put-text-property 60 90 'foo 'b)
    (put-text-property 90 120 'foo 'a)
    (should (equal (textprop-tests--single-changes 'foo)
                   '((20 60 90 120 201) (120 90 60 20 1))))
    ;; A property that is not there, and one that changes often.
    (should (equal (textprop-tests--single-changes 'bar) '((201) (1))))
    (should (= (next-single-char-property-change 1 'face) 3))
    (should (= (next-single-char-property-change 3 'face) 6))
    (should (= (previous-single-char-property-change 8 'face) 6))
    ;; LIMIT before, at and after the change, and beyond the buffer.
    (should (= (next-single-char-property-change 25 'foo nil 40) 40))
    (should (= (next-single-char-property-change 25 'foo nil 60) 60))
    (should (= (next-single-char-property-change 25 'foo nil 70) 60))
    (should (= (next-single-char-property-change 130 'foo nil 500) 201))
    (should (= (next-single-char-property-change 25 'foo nil 10) 10))
    (should (= (next-single-char-property-change
                25 'foo nil (copy-marker 40))
               40))
    (should (= (previous-single-char-property-change 100 'foo nil 95) 95))
    (should (= (previous-single-char-property-change 100 'foo nil 90) 90))
    (should (= (previous-single-char-property-change 100 'foo nil 70) 90))
    (should (= (previous-single-char-property-change 100 'foo nil 150) 150))
    (should (= (previous-single-char-property-change
                100 'foo nil (copy-marker 95))
               95))
    ;; The buffer as OBJECT, from another buffer.
    (let ((buffer (current-buffer)))
      (with-temp-buffer
        (should (equal (textprop-tests--single-changes 'foo buffer)
                       '((20 60 90 120 201) (120 90 60 20 1))))))
    ;; Narrowing.
    (narrow-to-region 25 100)
    (should (equal (textprop-tests--single-changes 'foo)
                   '((60 90 100) (90 60 25))))))

(ert-deftest textprop-tests-single-char-property-change-overlays ()
  "Test the single property scans with overlays."
  (textprop-tests--with-noise
    (put-text-property 20 60 'foo 'a)
    (put-text-property 60 90 'foo 'b)
    (put-text-property 90 120 'foo 'a)
    ;; An overlay that hides the text property, one above it, one with
    ;; the value of the text below it, one with a nil value, and
    ;; overlays without the property.
    (overlay-put (make-overlay 30 70) 'foo 'c)
    (let ((ov (make-overlay 40 50)))
      (overlay-put ov 'foo 'd)
      (overlay-put ov 'priority 5))
    (overlay-put (make-overlay 100 110) 'foo 'a)
    (overlay-put (make-overlay 75 80) 'foo nil)
    (overlay-put (make-overlay 10 150) 'face 'italic)
    (overlay-put (make-overlay 130 130) 'before-string "x")
    (should (equal (textprop-tests--single-changes 'foo)
                   '((20 30 40 50 70 90 120 201)
                     (120 90 70 50 40 30 20 1))))
    (should (= (next-single-char-property-change 30 'foo nil 35) 35))
    (should (= (next-single-char-property-change 30 'foo nil 45) 40))
    (should (= (previous-single-char-property-change 70 'foo nil 60) 60))
    (should (= (previous-single-char-property-change 70 'foo nil 45) 50))
    (narrow-to-region 35 65)
    (should (equal (textprop-tests--single-changes 'foo)
                   '((40 50 65) (50 40 35))))))

(ert-deftest textprop-tests-single-char-property-change-far ()
  "Test the single property scans with changes that are far away."
  (with-temp-buffer
    (insert (make-string 5000 ?x))
    (cl-loop for pos from 1 to 4990 by 10
             do (overlay-put (make-overlay pos (+ pos 15)) 'face 'bold))
    (should (equal (textprop-tests--single-changes 'foo) '((5001) (1))))
    (put-text-property 1000 3000 'foo 'a)
    (overlay-put (make-overlay 2000 4000) 'foo 'b)
    (overlay-put (make-overlay 4000 4500) 'foo 'b)
    (should (equal (textprop-tests--single-changes 'foo)
                   '((1000 2000 4500 5001) (4500 2000 1000 1))))
    (should (= (next-single-char-property-change 2500 'foo nil 4100) 4100))
    (should (= (previous-single-char-property-change 4400 'foo nil 2100)
               2100))))

(ert-deftest textprop-tests-single-char-property-change-indirect ()
  "Test the single property scans with properties found indirectly.
These are a `category' symbol, `char-property-alias-alist' and
`default-text-properties'."
  (textprop-tests--with-noise
    (put 'textprop-tests-category 'foo 'a)
    (put-text-property 20 40 'category 'textprop-tests-category)
    (put-text-property 40 60 'foo 'a)
    (put-text-property 60 80 'foo 'b)
    (overlay-put (make-overlay 100 120) 'category 'textprop-tests-category)
    (should (equal (textprop-tests--single-changes 'foo)
                   '((20 60 80 100 120 201) (120 100 80 60 20 1))))
    (setq-local char-property-alias-alist '((foo textprop-tests-alias)))
    (put-text-property 130 140 'textprop-tests-alias 'b)
    (put-text-property 140 150 'textprop-tests-alias 'c)
    (should (equal (textprop-tests--single-changes 'foo)
                   '((20 60 80 100 120 130 140 150 201)
                     (150 140 130 120 100 80 60 20 1))))
    (setq-local default-text-properties '(foo c))
    (should (equal (textprop-tests--single-changes 'foo)
                   '((20 60 80 100 120 130 140 201)
                     (140 130 120 100 80 60 20 1))))))

(ert-deftest textprop-tests-single-char-property-change-string ()
  "Test the single property scans in a string."
  (let ((string (concat "abc" (propertize "def" 'foo 1 'face 'bold)
                        (propertize "ghi" 'foo 1 'face 'italic)
                        (propertize "jkl" 'foo 2) "mno")))
    (should (equal (textprop-tests--single-changes 'foo string)
                   '((3 9 12 15) (12 9 3 0))))
    (should (equal (textprop-tests--single-changes 'face string)
                   '((3 6 9 15) (9 6 3 0))))
    (should (= (next-single-char-property-change 4 'foo string 7) 7))
    (should (= (next-single-char-property-change 4 'foo string 9) 9))
    (should (= (next-single-char-property-change 4 'foo string 11) 9))
    (should (= (next-single-char-property-change 13 'foo string 99) 99))
    (should (= (previous-single-char-property-change 8 'foo string 5) 5))
    (should (= (previous-single-char-property-change 8 'foo string 3) 3))
    (should (= (previous-single-char-property-change 8 'foo string 1) 3))))

(ert-deftest textprop-tests-single-char-property-change-cost ()
  "Test that the single property scans skip changes of other properties."
  :tags '(:expensive-test)
  (with-temp-buffer
    (dotimes (i 40000)
      (insert (propertize "some text " 'face (if (evenp i) 'bold 'italic))))
    (put-text-property 11 (- (point-max) 10) 'foo t)
    (let* ((beg 11) (end (- (point-max) 10))
           (time (lambda (fn)
                   (let ((best most-positive-fixnum))
                     (dotimes (_ 5)
                       (let ((start (float-time)))
                         (funcall fn)
                         (setq best (min best (- (float-time) start)))))
                     best)))
           ;; The scan of the text property alone, as the reference.
           (reference
            (funcall time
                     (lambda ()
                       (should (= (next-single-property-change beg 'foo)
                                  end))
                       (should (= (previous-single-property-change end 'foo)
                                  beg))))))
      (should (< (funcall time
                          (lambda ()
                            (should (= (next-single-char-property-change
                                        beg 'foo)
                                       end))
                            (should (= (previous-single-char-property-change
                                        end 'foo)
                                       beg))))
                 (* 4 reference))))))

(defun textprop-tests--check-multibyte-intervals (text run)
  "Check the properties of TEXT after making its buffer multibyte.
In the unibyte buffer, every RUN bytes have a property value of their
own.  A character gets the value of its first byte."
  (with-temp-buffer
    (insert text)
    (set-buffer-multibyte nil)
    (cl-loop for start from 1 below (point-max) by run
             do (put-text-property start (min (point-max) (+ start run))
                                   'p start))
    (set-buffer-multibyte t)
    (should (equal (buffer-string) text))
    (let ((string (buffer-string)))
      (cl-loop for pos from 1 below (point-max)
               for byte = (position-bytes pos)
               for value = (1+ (* run (/ (1- byte) run)))
               do (should (eq (get-text-property pos 'p) value))
                  (should (eq (get-text-property (1- pos) 'p string)
                              value))))
    (put-text-property 1 (point-max) 'p nil)
    (should-not (next-property-change 1))))

(ert-deftest textprop-tests-set-buffer-multibyte ()
  "Test text properties that change inside a character."
  (dolist (text (list "é中😀a\n" "😀😀😀" "a😀"
                      (apply #'concat (make-list 300 "é中😀a\n"))))
    (dolist (run '(1 2 3 5))
      (ert-info ((format "%d characters, runs of %d" (length text) run))
        (textprop-tests--check-multibyte-intervals text run))))
  (let ((chars [?a ?é ?中 ?😀 ?\n]))
    (dotimes (seed 50)
      (random (format "textprop %d" seed))
      (textprop-tests--check-multibyte-intervals
       (apply #'string (cl-loop repeat (random 400)
                                collect (aref chars (random 5))))
       (1+ (random 4))))))

(provide 'textprop-tests)
;;; textprop-tests.el ends here
