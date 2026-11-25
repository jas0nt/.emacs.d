;;; init-orbyte.el --- orbyte configuration -*- lexical-binding: t; -*-

;;; Commentary:
;; orbyte lives in site-lisp.  Cursor shapes, mode-line indicators, the SPC
;; leader and the Insert/search behaviour are fixed in the package, so only
;; the mode list and personal key bindings live here.

;;; Code:

(defun my/bing-dict-at-point ()
  "Show the dictionary entry for the word at point."
  (interactive)
  (if-let ((word (thing-at-point 'word t)))
      (bing-dict-brief word)
    (user-error "No word at point")))

(use-package orbyte
  :ensure nil
  :load-path "site-lisp"
  :demand t
  :bind
  ((:map orbyte-normal-map
         ("s" . cxc/er-expand)
         ("m" . cxc/er-mark-map)
         ("x" . markmacro-command-map)
         ("K" . my/bing-dict-at-point))
   (:map orbyte-g-map
         ("l" . avy-goto-line)
         ("m" . evilmi-jump-items-native))
   (:map orbyte-motion-map
         ("j" . next-line)
         ("k" . previous-line)))
  :config
  ;; Normal state for modes that edit text.  Motion state is picked
  ;; automatically for buffers where letters do not insert text (dired, help,
  ;; magit, ...), so SPC is the leader there too; terminals are excluded by
  ;; the package.  Set before enabling the global mode, since the state of
  ;; existing buffers is chosen when it is turned on.
  (setq orbyte-modes '(text-mode
                       wdired-mode
                       prog-mode
                       conf-mode
                       fundamental-mode))
  (orbyte-global-mode 1))

;; Komet's plain-key policy: C-x prefers Control when it is bound, while
;; the help prefix prefers the plain key.  Add ("C-x" ?b ...) here if
;; wanted; SPC always forces the plain key for one key.
(setq komet-literal-preferences '(("C-h" . t)))

(provide 'init-orbyte)
;;; init-orbyte.el ends here
