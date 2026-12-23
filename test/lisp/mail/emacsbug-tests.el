;;; emacsbug-tests.el --- Tests for emacsbug.el  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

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
(require 'emacsbug)
(require 'url-parse)
(require 'url-util)

(ert-deftest emacsbug-tests-issue ()
  "Test that a URL as address opens a page with the text filled in."
  (let* ((report-emacs-bug-address "https://example.org/issues")
         (emacs-build-system "some-host")
         (system-configuration-options
          (format "--prefix=%s" (expand-file-name "~/some-dir")))
         (opened nil)
         (browse-url-browser-function (lambda (url &rest _) (setq opened url))))
    (report-emacs-bug "Crash & \"burn\" #1")
    (should (string-prefix-p "https://example.org/issues/new?" opened))
    ;; GitHub fails on URLs that are not much longer.
    (should (< (length opened) 6000))
    (let* ((query (url-parse-query-string
                   (cadr (split-string (url-filename
                                        (url-generic-parse-url opened))
                                       "?"))
                   nil t))
           (body (cadr (assoc "body" query))))
      (should (equal (cadr (assoc "title" query)) "Crash & \"burn\" #1"))
      (should (string-search (concat "GNU Emacs " emacs-version) body))
      (should-not (string-search "some-host" body))
      (should (string-search "--prefix=~/some-dir" body)))))

(provide 'emacsbug-tests)

;;; emacsbug-tests.el ends here
