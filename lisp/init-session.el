;;; init-session.el --- Session persistence configuration -*- lexical-binding: t -*-

;; -----------------------------------------------------------------------
;; Desktop
;; -----------------------------------------------------------------------

;; Desktop restore is off on purpose: the dashboard, recentf and save-place
;; already cover "pick up where I left off", and restoring window layouts
;; fights with dired-tabs / project buffers.  `desktop-dirname' is still
;; pointed into cache/ by `my-set-cache-files' (init-generic.el), so turning
;; it back on needs no other change.
(desktop-save-mode -1)

;; -----------------------------------------------------------------------
;; Minibuffer / search history
;; -----------------------------------------------------------------------
(use-package savehist
  :init
  (savehist-mode))

;; -----------------------------------------------------------------------
;; Cursor position persistence (per file)
;; -----------------------------------------------------------------------
(save-place-mode 1)

;; -----------------------------------------------------------------------
;; Emacs server
;; -----------------------------------------------------------------------
;; Let `emacsclient' reach this instance: the desktop's file-manager
;; hotkey (Mod+E, see ~/scripts/desktop.sh) opens Dired in a new frame
;; with `emacsclient -c', which needs the server to be running.
(use-package server
  :ensure nil
  :config
  (unless (server-running-p)
    (server-start)))

;; -----------------------------------------------------------------------
;; Termination signals
;; -----------------------------------------------------------------------
;; Route SIGTERM/SIGHUP (systemd shutdown, `pkill -TERM') through
;; `kill-emacs', so `kill-emacs-hook' runs and state is saved, e.g.
;; dired-satchel puts its running operation back to pending.  Only bind
;; signals nobody else handles.
(defun my/signal-quit-emacs ()
  "Quit Emacs on a termination signal."
  (interactive)
  (kill-emacs))

(dolist (sig '([sigterm] [sighup]))
  (unless (lookup-key special-event-map sig)
    (define-key special-event-map sig #'my/signal-quit-emacs)))

;; -----------------------------------------------------------------------
;; Recent files
;; -----------------------------------------------------------------------
;; Required by `consult-recent-file' (used in init-keys.el).
(recentf-mode 1)
(setq recentf-max-saved-items 500
      recentf-max-menu-items 25)

(provide 'init-session)
;;; init-session.el ends here
