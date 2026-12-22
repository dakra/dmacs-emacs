;;; smerge-mode-tests.el --- Tests for smerge-mode.el  -*- lexical-binding:t -*-

;; Copyright (C) 2017-2026 Free Software Foundation, Inc.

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

;;; Code:

(require 'smerge-mode)

(ert-deftest smerge-mode-test-empty-hunk ()
  "Regression test for bug #25555"
  (with-temp-buffer
    (insert "<<<<<<< one\n")
    (save-excursion
      (insert "=======\nLLL\n>>>>>>> end\n"))
    (smerge-mode)
    (smerge-keep-current)
    (should (equal (buffer-substring (point-min) (point-max)) ""))))

(defun smerge-mode-tests--refined (text1 text2)
  "Refine TEXT1 and TEXT2 and return the parts that are highlighted.
The value is a list (PARTS1 PARTS2)."
  (with-temp-buffer
    (insert text1)
    (let ((middle (point)))
      (insert text2)
      (smerge-refine-regions (point-min) middle middle (point-max)
                             nil nil '((face . removed)) '((face . added)))
      (mapcar (lambda (face)
                (mapcar (lambda (ol)
                          (buffer-substring (overlay-start ol)
                                            (overlay-end ol)))
                        (sort (seq-filter
                               (lambda (ol) (eq face (overlay-get ol 'face)))
                               (overlays-in (point-min) (point-max)))
                              :key #'overlay-start)))
              '(removed added)))))

(ert-deftest smerge-mode-test-refine-regions ()
  (should (equal (smerge-mode-tests--refined "a long line\n" "a long line\n")
                 '(nil nil)))
  (should (equal (smerge-mode-tests--refined "the old word\nand 12\n"
                                             "the new word\nand 13\n")
                 '(("old" "12") ("new" "13"))))
  (should (equal (smerge-mode-tests--refined "foo(bar)\n" "foo(bar,baz)\n")
                 '(nil (",baz"))))
  (should (equal (smerge-mode-tests--refined "one\nthree\n"
                                             "one\ntwo\nthree\n")
                 '(nil ("two")))))

(ert-deftest smerge-mode-test-refine-regions-partial-word ()
  "Regions can end inside a word."
  (dolist (smerge-refine-weight-hack '(t nil))
    (with-temp-buffer
      (insert "foo bar\nfoo b zz")
      (smerge-refine-regions 1 6 9 (point-max) nil nil
                             '((face . diff-refine-removed))
                             '((face . diff-refine-added)))
      (should (equal (mapcar (lambda (ov)
                               (buffer-substring-no-properties
                                (overlay-start ov) (overlay-end ov)))
                             (seq-filter (lambda (ov) (overlay-get ov 'face))
                                         (overlays-in 1 (point-max))))
                     '("zz"))))))

(ert-deftest smerge-mode-test-refine-regions-whitespace ()
  (let ((smerge-refine-weight-hack nil))
    (should (equal (smerge-mode-tests--refined "a  b\tc\n" "a b  c\n")
                   '(nil nil)))
    (let ((smerge-refine-ignore-whitespace nil))
      (should (equal (smerge-mode-tests--refined "a b\n" "a\tb\n")
                     '((" ") ("\t")))))))

(ert-deftest smerge-mode-test-refine-other-pos ()
  "Test the positions of the unchanged text in the other region."
  (with-temp-buffer
    (insert "\nfoo baz\nbar\nfoo baz end\nnew\nbar\n")
    (smerge-refine-regions 2 14 14 (point-max) nil nil
                           '((face . removed)) '((face . added)))
    (dolist (pair '((2 . 14) (6 . 18) (8 . 20) (10 . 30) (12 . 32)))
      (should (= (smerge--refine-other-pos (car pair)) (cdr pair)))
      (should (= (smerge--refine-other-pos (cdr pair)) (car pair))))))

(provide 'smerge-mode-tests)

;;; smerge-mode-tests.el ends here
