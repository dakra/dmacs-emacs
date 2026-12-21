;;; xdisp-tests.el --- tests for xdisp.c functions -*- lexical-binding: t -*-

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

;;; Code:

(require 'ert)

(defmacro xdisp-tests--in-minibuffer (&rest body)
  (declare (debug t) (indent 0))
  `(catch 'result
     (minibuffer-with-setup-hook
         (lambda ()
           (let ((redisplay-skip-initial-frame nil)
                 (executing-kbd-macro nil)) ;Don't skip redisplay
             (throw 'result (progn . ,body))))
       (let ((executing-kbd-macro t)) ;Force real minibuffer in `read-string'.
         (read-string "toto: ")))))

(ert-deftest xdisp-tests--minibuffer-resizing () ;; bug#43519
  (should
   (equal
    t
    (xdisp-tests--in-minibuffer
      (insert "hello")
      (let ((ol (make-overlay (point) (point)))
            (max-mini-window-height 1)
            (text (copy-sequence "askdjfhaklsjdfhlkasjdfhklasdhflkasdhflkajsdhflkashdfkljahsdlfkjahsdlfkjhasldkfhalskdjfhalskdfhlaksdhfklasdhflkasdhflkasdhflkajsdhklajsdgh")))
        ;; (save-excursion (insert text))
        ;; (sit-for 2)
        ;; (delete-region (point) (point-max))
        (put-text-property 0 1 'cursor t text)
        (overlay-put ol 'after-string text)
        (redisplay 'force)
        ;; Make sure we do the see "hello" text.
        (prog1 (equal (window-start) (point-min))
          ;; (list (window-start) (window-end) (window-width))
          (delete-overlay ol)))))))

(ert-deftest xdisp-tests--minibuffer-scroll () ;; bug#44070
  (let ((posns
         (xdisp-tests--in-minibuffer
           (let ((max-mini-window-height 4))
             (dotimes (_ 80) (insert "\nhello"))
             (goto-char (point-min))
             (redisplay 'force)
             (goto-char (point-max))
             ;; A simple edit like removing the last `o' shouldn't cause
             ;; the rest of the minibuffer's text to move.
             (list
              (progn (redisplay 'force) (window-start))
              (progn (delete-char -1)
                     (redisplay 'force) (window-start))
              (progn (goto-char (point-min)) (redisplay 'force)
                     (goto-char (point-max)) (redisplay 'force)
                     (window-start)))))))
    (should (equal (nth 0 posns) (nth 1 posns)))
    (should (equal (nth 1 posns) (nth 2 posns)))))

(ert-deftest xdisp-tests--window-text-pixel-size () ;; bug#45748
  (with-temp-buffer
    (insert "xxx")
    (switch-to-buffer (current-buffer))
    (let* ((char-width (frame-char-width))
           (size (window-text-pixel-size nil t t))
           (width-in-chars (/ (car size) char-width)))
      (should (equal width-in-chars 3)))))

(ert-deftest xdisp-tests--window-text-pixel-size-leading-space () ;; bug#45748
  (with-temp-buffer
    (insert " xx")
    (switch-to-buffer (current-buffer))
    (let* ((char-width (frame-char-width))
           (size (window-text-pixel-size nil t t))
           (width-in-chars (/ (car size) char-width)))
      (should (equal width-in-chars 3)))))

(ert-deftest xdisp-tests--window-text-pixel-size-trailing-space () ;; bug#45748
  (with-temp-buffer
    (insert "xx ")
    (switch-to-buffer (current-buffer))
    (let* ((char-width (frame-char-width))
           (size (window-text-pixel-size nil t t))
           (width-in-chars (/ (car size) char-width)))
      (should (equal width-in-chars 3)))))

(ert-deftest xdisp-tests--find-directional-overrides-case-1 ()
  (with-temp-buffer
    (insert "\
int main() {
  bool isAdmin = false;
  /*‮ }⁦if (isAdmin)⁩ ⁦ begin admins only */
  printf(\"You are an admin.\\n\");
  /* end admins only ‮ { ⁦*/
  return 0;
}")
    (goto-char (point-min))
    (should (eq (bidi-find-overridden-directionality (point-min) (point-max)
                                                     nil)
                46))))

(ert-deftest xdisp-tests--find-directional-overrides-case-2 ()
  (with-temp-buffer
    (insert "\
#define is_restricted_user(user)			\\
  !strcmp (user, \"root\") ? 0 :			\\
  !strcmp (user, \"admin\") ? 0 :			\\
  !strcmp (user, \"superuser‮⁦? 0 : 1⁩ ⁦\")⁩‬

int main () {
  printf (\"root: %d\\n\", is_restricted_user (\"root\"));
  printf (\"admin: %d\\n\", is_restricted_user (\"admin\"));
  printf (\"superuser: %d\\n\", is_restricted_user (\"superuser\"));
  printf (\"luser: %d\\n\", is_restricted_user (\"luser\"));
  printf (\"nobody: %d\\n\", is_restricted_user (\"nobody\"));
}")
    (goto-char (point-min))
    (should (eq (bidi-find-overridden-directionality (point-min) (point-max)
                                                     nil)
                138))))

(ert-deftest xdisp-tests--find-directional-overrides-case-3 ()
  (with-temp-buffer
    (insert "\
#define is_restricted_user(user)			\\
  !strcmp (user, \"root\") ? 0 :			\\
  !strcmp (user, \"admin\") ? 0 :			\\
  !strcmp (user, \"superuser‮⁦? '#' : '!'⁩ ⁦\")⁩‬

int main () {
  printf (\"root: %d\\n\", is_restricted_user (\"root\"));
  printf (\"admin: %d\\n\", is_restricted_user (\"admin\"));
  printf (\"superuser: %d\\n\", is_restricted_user (\"superuser\"));
  printf (\"luser: %d\\n\", is_restricted_user (\"luser\"));
  printf (\"nobody: %d\\n\", is_restricted_user (\"nobody\"));
}")
    (goto-char (point-min))
    (should (eq (bidi-find-overridden-directionality (point-min) (point-max)
                                                     nil)
                138))))

(ert-deftest test-get-display-property ()
  (with-temp-buffer
    (insert (propertize "foo" 'face 'bold 'display '(height 2.0)))
    (should (equal (get-display-property 2 'height) 2.0)))
  (with-temp-buffer
    (insert (propertize "foo" 'face 'bold 'display '((height 2.0)
                                                     (space-width 2.0))))
    (should (equal (get-display-property 2 'height) 2.0))
    (should (equal (get-display-property 2 'space-width) 2.0)))
  (with-temp-buffer
    (insert (propertize "foo bar" 'face 'bold
                        'display '[(height 2.0)
                                   (space-width 20)]))
    (should (equal (get-display-property 2 'height) 2.0))
    (should (equal (get-display-property 2 'space-width) 20))))

(ert-deftest test-messages-buffer-name ()
  (should
   (equal
    (let ((messages-buffer-name "test-message"))
      (message "foo")
      (with-current-buffer messages-buffer-name
        (buffer-string)))
    "foo\n")))

(ert-deftest xdisp-test-format-mode-line ()
  ;; 'format-mode-line' returns an empty string with no properties in
  ;; noninteractive sessions.
  (skip-when noninteractive)
  (with-temp-buffer
    (insert (format-mode-line " " t))
    (should (equal (buffer-string) #(" " 0 1 (face mode-line-active)))))
  (with-temp-buffer
    (insert (format-mode-line
             (propertize "x" 'face 'bold-italic)
             1200000000000000000000000000))
    (should (null (get-text-property 1 'face))))
  (should
   (equal
    (text-properties-at
     0
     (format-mode-line '((:propertize "Hello!" face bold)) 'mode-line))
    (list 'face '(bold mode-line) 'mode-line-elt-no 3)))
  (with-temp-buffer
    ;; This test is due to Markus Triska <triska@metalevel.at>.
    (let ((m1 (format-mode-line mode-line-format nil))
	  (m2 (format-mode-line mode-line-format 'default))
	  s1 s2)
      (font-lock-mode 0)
      (insert "\n")
      (insert m1)
      (setq s1 (buffer-text-pixel-size))
      (erase-buffer)
      (insert "\n")
      (insert m2)
      (setq s2 (buffer-text-pixel-size))
      (should (equal m1 m2))
      (should (equal s1 s2)))))

(ert-deftest xdisp-test-buffer-text-pixel-size ()
  "Test handling of invalid/killed buffers in `buffer-text-pixel-size'."
  (should (buffer-text-pixel-size "*scratch*"))
  (should (equal (should-error (buffer-text-pixel-size "no-such-buffer"))
                 '(error "No buffer named no-such-buffer")))
  (kill-buffer "*scratch*")
  (should-error (buffer-text-pixel-size "*scratch*")))

(defmacro xdisp-tests--with-hidden-lines (nlines noise &rest body)
  "Run BODY in a window with a buffer that has NLINES lines to hide.
The buffer is \"head\", NLINES lines of 50 characters and \"tail\".
BODY can use the variable `end', the position after the last of the
NLINES lines.  If NOISE is non-nil, the `face' property changes on
every one of these lines."
  (declare (indent 2) (debug t))
  `(save-window-excursion
     (with-temp-buffer
       (insert "head\n")
       (dotimes (i ,nlines)
         (insert (make-string 49 ?x) "\n")
         (when ,noise
           (put-text-property (- (point) 50) (point)
                              'face (if (= (% i 2) 0) 'bold 'italic))))
       (let ((end (point)))
         (insert "tail\n")
         (setq-local truncate-lines t)
         (set-window-buffer nil (current-buffer))
         ,@body))))

(defun xdisp-tests--text-size (from to)
  "Return the size of the text from FROM to TO in character cells.
The value is a cons (COLUMNS . LINES)."
  (let ((size (window-text-pixel-size nil from to)))
    (cons (/ (car size) (frame-char-width))
          (/ (cdr size) (frame-char-height)))))

(ert-deftest xdisp-tests--hidden-lines ()
  "Test the size of text with hidden lines.
The hidden text ends with a newline, so \"head\" and \"tail\" are on
one screen line."
  (pcase-dolist
      (`(,name ,hide ,all ,tail)
       `((text
          ,(lambda (beg end) (put-text-property beg end 'invisible t))
          (8 . 1) (8 . 1))
         (overlay
          ,(lambda (beg end)
             (overlay-put (make-overlay beg end) 'invisible t))
          (8 . 1) (8 . 1))
         (two-values
          ,(lambda (beg end)
             (put-text-property beg 480 'invisible 'foo)
             (overlay-put (make-overlay 480 end) 'invisible 'bar))
          (8 . 1) (8 . 1))
         (ellipsis
          ,(lambda (beg end)
             (setq buffer-invisibility-spec '((foo . t)))
             (put-text-property beg end 'invisible 'foo))
          (11 . 1) (11 . 1))
         (not-in-spec
          ,(lambda (beg end)
             (setq buffer-invisibility-spec '((foo . t)))
             (put-text-property beg end 'invisible 'bar))
          (49 . 22) (4 . 1))
         (this-window
          ,(lambda (beg end)
             (let ((ov (make-overlay beg end)))
               (overlay-put ov 'invisible t)
               (overlay-put ov 'window (selected-window))))
          (8 . 1) (8 . 1))
         (other-window
          ,(lambda (beg end)
             (let ((ov (make-overlay beg end)))
               (overlay-put ov 'invisible t)
               (overlay-put ov 'window (minibuffer-window))))
          (49 . 22) (4 . 1))))
    (dolist (noise '(nil t))
      (ert-info ((format "%s, noise %s" name noise))
        (xdisp-tests--with-hidden-lines 20 noise
          (funcall hide 5 end)
          (should (equal (xdisp-tests--text-size 1 (point-max)) all))
          ;; The width includes the text before the position on its
          ;; screen line.
          (should (equal (xdisp-tests--text-size (+ end 2) (point-max)) tail))
          (goto-char (+ end 2))
          (should (= (line-pixel-height) (frame-char-height))))))))

(defun xdisp-tests--min-time (function)
  "Return the shortest of five timings of a call of FUNCTION, in seconds."
  (let ((best most-positive-fixnum))
    (dotimes (_ 5)
      (let ((start (float-time)))
        (funcall function)
        (setq best (min best (- (float-time) start)))))
    best))

(ert-deftest xdisp-tests--hidden-lines-cost ()
  "Test the cost of crossing hidden lines in the display code.
`window-text-pixel-size' over hidden lines must not take much longer
than a search for the end of their `invisible' property, although
`face' changes on every hidden line.  `line-pixel-height' after
hidden lines, which goes back to the start of the screen line, must
not depend on their number."
  :tags '(:expensive-test)
  (xdisp-tests--with-hidden-lines 20000 t
    (put-text-property 5 end 'invisible t)
    (should (< (xdisp-tests--min-time
                (lambda ()
                  (window-text-pixel-size nil 1 (point-max))))
               (* 4 (xdisp-tests--min-time
                     (lambda ()
                       (next-single-property-change 5 'invisible)))))))
  (let ((times
         (mapcar (lambda (nlines)
                   (xdisp-tests--with-hidden-lines nlines nil
                     (put-text-property 5 end 'invisible t)
                     (goto-char (+ end 2))
                     (xdisp-tests--min-time
                      (lambda ()
                        (dotimes (_ 100)
                          (ignore (line-pixel-height)))))))
                 '(1000 100000))))
    (should (< (cadr times) (* 20 (car times))))))

(ert-deftest xdisp-tests--bidi-overridden-current-buffer ()
  "`bidi-find-overridden-directionality' keeps the current buffer."
  (let ((redisplay--inhibit-bidi nil)
        (other (generate-new-buffer " *other*")))
    (unwind-protect
        (with-temp-buffer
          (let ((buffer (current-buffer)))
            (bidi-find-overridden-directionality 1 1 other)
            (should (eq (current-buffer) buffer))
            (should-error (bidi-find-overridden-directionality 1 9 other))
            (should (eq (current-buffer) buffer))
            (with-current-buffer other (insert "abc\ndef"))
            (should-not (bidi-find-overridden-directionality 1 8 other))
            (should (eq (current-buffer) buffer))))
      (kill-buffer other))))

;;; xdisp-tests.el ends here
