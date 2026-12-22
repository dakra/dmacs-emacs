;;; xt-mouse-tests.el --- Test suite for xt-mouse.  -*- lexical-binding: t; -*-

;; Copyright (C) 2016-2026 Free Software Foundation, Inc.

;; Author: Philipp Stephani <phst@google.com>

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

(require 'xt-mouse)

;; FIXME: this doesn't work when called inside a non-batch mode Emacs
;; session.
(defmacro with-xterm-mouse-mode (&rest body)
  "Run BODY with `xterm-mouse-mode' temporarily enabled."
  (declare (indent 0))
  (when noninteractive
    `(let ((width (frame-width))
           (height (frame-height)))
       (unwind-protect
           (progn
             ;; Make the frame huge so that the test input events below
             ;; don't hit the menu bar.
             (set-frame-width nil (max width 2000))
             (set-frame-height nil (max height 2000))
             (cl-letf (;; Reset XTerm parameters so that the tests don't
                       ;; get confused.
                       ((terminal-parameter nil 'xterm-mouse-x) nil)
                       ((terminal-parameter nil 'xterm-mouse-y) nil)
                       ((terminal-parameter nil 'xterm-mouse-last-down) nil)
                       ((terminal-parameter nil 'xterm-mouse-last-click) nil))
               (unwind-protect
                   (progn
                     ;; `xterm-mouse-mode' doesn't work in the initial
                     ;; terminal.  Since we can't create a second
                     ;; terminal in batch mode, fake it temporarily.
                     (cl-letf (((symbol-function 'frame-initial-p) #'ignore))
                       (xterm-mouse-mode 1))
                     ,@body)
                 (xterm-mouse-mode 0))))
         (set-frame-width nil width)
         (set-frame-height nil height)))))

(ert-deftest xt-mouse-tracking-basic ()
  (should (equal (xterm-mouse-tracking-enable-sequence)
                 "\e[?1000h\e[?1003h\e[?1006h"))
  (should (equal (xterm-mouse-tracking-disable-sequence)
                 "\e[?1006l\e[?1003l\e[?1000l"))
  (with-xterm-mouse-mode
    (should xterm-mouse-mode)
    (should (terminal-parameter nil 'xterm-mouse-mode))
    (should-not (terminal-parameter nil 'xterm-mouse-utf-8))
    (let* ((unread-command-events (append "\e[M%\xD9\x81"
                                          "\e[M'\xD9\x81" nil))
           (key (read-key)))
      (should (consp key))
      (cl-destructuring-bind (event-type position . rest) key
        (should (equal event-type 'S-mouse-2))
        (should (consp position))
        (cl-destructuring-bind (_ _ xy . rest) position
          (should (equal xy '(184 . 95))))))))

(ert-deftest xt-mouse-tracking-utf-8 ()
  (let ((xterm-mouse-utf-8 t))
    (should (equal (xterm-mouse-tracking-enable-sequence)
                   "\e[?1000h\e[?1003h\e[?1005h\e[?1006h"))
    (should (equal (xterm-mouse-tracking-disable-sequence)
                   "\e[?1006l\e[?1005l\e[?1003l\e[?1000l"))
    (with-xterm-mouse-mode
      (should xterm-mouse-mode)
      (should (terminal-parameter nil 'xterm-mouse-mode))
      (should (terminal-parameter nil 'xterm-mouse-utf-8))
      ;; The keyboard driver doesn't decode bytes in
      ;; `unread-command-events'.
      (let* ((unread-command-events (append "\e[M%\u0640\u0131"
                                            "\e[M'\u0640\u0131" nil))
             (key (read-key)))
        (should (consp key))
        (cl-destructuring-bind (event-type position . rest) key
          (should (equal event-type 'S-mouse-2))
          (should (consp position))
          (cl-destructuring-bind (_ _ xy . rest) position
            (should (equal xy '(1567 . 271)))))))))

(ert-deftest xt-mouse-tracking-sgr ()
  (with-xterm-mouse-mode
    (should xterm-mouse-mode)
    (should (terminal-parameter nil 'xterm-mouse-mode))
    (should-not (terminal-parameter nil 'xterm-mouse-utf-8))
    (let* ((unread-command-events (append "\e[<5;1569;273;M"
                                          "\e[<5;1569;273;m" nil))
           (key (read-key)))
      (should (consp key))
      (cl-destructuring-bind (event-type position . rest) key
        (should (equal event-type 'S-mouse-2))
        (should (consp position))
        (cl-destructuring-bind (_ _ xy . rest) position
          (should (equal xy '(1568 . 271))))))))

;; The tests below call `xterm-mouse-translate-1' directly, which needs no
;; terminal and works in the window of the batch frame.

(defun xt-mouse-tests--translate (extension &rest reports)
  "Return the events that mouse REPORTS are translated to.
REPORTS are strings without the prefix that introduces a report, in the
protocol EXTENSION (see `xterm-mouse-event').  The value has an element
\(TYPE START-COLUMN END-COLUMN) for each event."
  (with-temp-buffer
    (dotimes (_ 8) (insert "abcdefgh\n"))
    (save-window-excursion
      (delete-other-windows)
      (set-window-buffer nil (current-buffer))
      (cl-letf (((terminal-parameter nil 'xterm-mouse-last-down) nil)
                ((terminal-parameter nil 'xterm-mouse-last-click) nil))
        (mapcan
         (lambda (report)
           (let ((unread-command-events (append report nil)))
             (mapcar (lambda (event)
                       (list (car event)
                             (car (posn-col-row (event-start event)))
                             (car (posn-col-row (event-end event)))))
                     (append (xterm-mouse-translate-1 extension)
                             unread-command-events))))
         reports)))))

(ert-deftest xt-mouse-drag-event-kind ()
  "The symbol of a drag event has the property `event-kind'."
  (skip-unless noninteractive)
  (cl-letf (((get 'drag-mouse-1 'event-kind) nil)
            (track-mouse nil))
    (should (equal (xt-mouse-tests--translate 1006 "0;3;4M" "0;6;4m")
                   '((down-mouse-1 2 2) (drag-mouse-1 2 5))))
    (should (eq (get 'drag-mouse-1 'event-kind) 'mouse-click))))

(ert-deftest xt-mouse-wheel-while-button-held ()
  "A wheel event leaves the press of a held button alone."
  (skip-unless noninteractive)
  (dolist (wheel '(wheel-up mouse-4))
    (let ((track-mouse nil)
          (mouse-wheel-buttons (and (eq wheel 'wheel-up)
                                    '((4 . wheel-up)))))
      ;; At the position of the press, then at another one.
      (should (equal (xt-mouse-tests--translate
                      1006 "0;3;4M" "64;3;4M" "0;6;4m")
                     `((down-mouse-1 2 2) (,wheel 2 2) (drag-mouse-1 2 5))))
      (should (equal (xt-mouse-tests--translate
                      1006 "0;3;4M" "64;4;4M" "0;6;4m")
                     `((down-mouse-1 2 2) (,wheel 3 3) (drag-mouse-1 2 5))))))
  (let ((track-mouse t)
        (mouse-wheel-buttons '((4 . wheel-up))))
    (should (equal (xt-mouse-tests--translate
                    1006 "0;3;4M" "64;4;4M" "0;6;4m")
                   '((down-mouse-1 2 2) (wheel-up 3 3)
                     (mouse-movement 5 5) (drag-mouse-1 2 5))))))

(ert-deftest xt-mouse-wheel-while-button-held-default-protocol ()
  "The release after a wheel event is that of the button pressed.
In the default protocol a release report does not name the button."
  (skip-unless noninteractive)
  (let ((track-mouse nil)
        (mouse-wheel-buttons '((4 . wheel-up))))
    (should (equal (xt-mouse-tests--translate nil "\"#$" "`$$" "#&$")
                   '((down-mouse-3 2 2) (wheel-up 3 3) (drag-mouse-3 2 5))))))

(ert-deftest xt-mouse-wheel-without-button ()
  "A wheel report is translated to one event."
  (skip-unless noninteractive)
  (let ((mouse-wheel-buttons '((4 . wheel-up) (5 . wheel-down)
                               (6 . wheel-left) (7 . wheel-right))))
    (should (equal (xt-mouse-tests--translate
                    1006 "64;3;4M" "65;3;4M" "66;3;4M" "67;3;4M" "84;3;4M")
                   '((wheel-up 2 2) (wheel-down 2 2) (wheel-left 2 2)
                     (wheel-right 2 2) (C-S-wheel-up 2 2)))))
  (let ((mouse-wheel-buttons nil))
    (should (equal (xt-mouse-tests--translate 1006 "64;3;4M" "67;3;4M")
                   '((mouse-4 2 2) (mouse-7 2 2))))))

(ert-deftest xt-mouse-double-click-with-motion ()
  "Motion reports do not end a double click."
  (skip-unless noninteractive)
  (let ((track-mouse t)
        (double-click-time t))
    (should (equal (xt-mouse-tests--translate
                    1006 "0;3;4M" "0;3;4m" "35;3;4M" "0;3;4M" "32;3;4M"
                    "0;3;4m")
                   '((down-mouse-1 2 2) (mouse-1 2 2) (mouse-movement 2 2)
                     (double-down-mouse-1 2 2) (mouse-movement 2 2)
                     (double-mouse-1 2 2))))))

(ert-deftest xt-mouse-drag-to-mode-line ()
  "A drag can end outside of the text area."
  (skip-unless noninteractive)
  (let* ((track-mouse nil)
         (mode-line-row (1+ (nth 3 (window-edges nil t))))
         (events (xt-mouse-tests--translate
                  1006 "0;3;4M" (format "0;3;%dm" mode-line-row))))
    (should (equal (mapcar #'car events) '(down-mouse-1 drag-mouse-1)))))

;;; xt-mouse-tests.el ends here
