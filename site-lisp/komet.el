;;; komet.el --- Key sequences without modifiers -*- lexical-binding: t; -*-

;; Version: 0.2.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: convenience, keys

;;; Commentary:

;; `komet' is a command, not a mode or a state.  Bind it to any key in
;; any keymap (a modal editing package's leader, a plain prefix map, a
;; global key) and it lets you type key sequences without holding
;; modifiers.  With the defaults:
;;
;;   f         => C-c f      (leader; C-c C-f if C-c f is unbound)
;;   c e       => C-c C-e    (c starts the C-c prefix explicitly)
;;   c SPC e   => C-c e      (SPC makes the next key literal)
;;   SPC       => C-c SPC
;;   x f       => C-x C-f
;;   x SPC b   => C-x b      (SPC makes the next key literal)
;;   m x       => M-x
;;   g f       => C-M-f
;;
;; (each line above is what you type after the key `komet' is bound to.)
;;
;; Rules, in order:
;;  1. The first key may be a modifier key (`komet-modifier-keys', m / g
;;     by default), a prefix key (`komet-prefix-keys', x / h / c by
;;     default), or anything else, which is taken below
;;     `komet-leader-prefix'.  The leader prefers the plain key and only
;;     falls back to Control when the plain key is unbound.  The
;;     explicit C-c prefix (c) uses the rules below instead, so c e
;;     reaches C-c C-e even when C-c e is also bound.
;;  2. Later keys use Control when C-<key> is bound after the keys typed
;;     so far, otherwise the plain key.  `komet-literal-preferences'
;;     (nil by default) lists prefixes and keys that should prefer the
;;     plain key instead (C-x b, C-h f, ...).  A character is turned
;;     into Control only when that is a distinct event: `@' is C-SPC
;;     and `[' is ESC, so neither is ever converted implicitly.
;;  3. SPC (`komet-literal-key') before a key forces the plain key; m and
;;     g before a key add Meta or Control-Meta.
;;  4. DEL goes back one step, C-g or ESC cancels, and ? describes the
;;     bindings under the prefix typed so far.  A key that would make the
;;     sequence undefined is ignored with a message, leaving the previous
;;     prefix in place so that you can retry or use DEL.
;;
;; With `which-key-mode' on, the bindings under the current prefix are
;; shown after `komet-popup-delay' seconds.  Without it a plain echo-area
;; listing is used (see `komet-fallback-display').
;;
;; The final key sequence is replayed through the normal command loop,
;; so `this-command-keys', `last-command-event' and friends are the real
;; thing.  `last-command' is left untouched, so commands that depend on
;; it (`undo', `yank-pop') keep working.
;;
;; Entry points for a fixed prefix can be defined with
;; `komet-define-entry':
;;
;;   (komet-define-entry komet-ctl-x "C-x")
;;   (keymap-set my-leader-map "x" #'komet-ctl-x)
;;
;; The resolver (`komet--step', `komet--status') is UI-free: the binding
;; lookup is passed in as a function, so it can be exercised without
;; reading keys or drawing a popup.
;;
;; Usage:
;;   (require 'komet)
;;   (keymap-set some-normal-state-map "SPC" #'komet)

;;; Code:

(require 'cl-lib)
(require 'seq)

(defvar which-key-mode)
(declare-function which-key--create-buffer-and-show "which-key")
(declare-function which-key--hide-popup "which-key")

;;;; Customization

(defgroup komet nil
  "Type key sequences without modifier keys."
  :group 'convenience
  :prefix "komet-")

(defcustom komet-leader-prefix "C-c"
  "Key sequence below which unrecognised first keys are looked up.
Nil means there is no leader: an unrecognised first key is resolved
like any later key rather than below a fixed prefix."
  :type '(choice (const :tag "No leader" nil) string)
  :group 'komet)

(defcustom komet-prefix-keys '((?x . "C-x") (?h . "C-h") (?c . "C-c"))
  "First keys that stand for a whole prefix key.
Each element is (CHAR . KEY-DESCRIPTION).  The `c' entry makes the
leader an explicit prefix, so the Control variants that the leader
cannot reach (keys where both the plain and the Control binding exist)
are available below it."
  :type '(alist :key-type character :value-type string)
  :group 'komet)

(defcustom komet-modifier-keys '((?m . (meta)) (?g . (control meta)))
  "Keys that add modifiers to the next key.
Each element is (CHAR . MODIFIERS), MODIFIERS being a list of `control',
`meta', `shift', `super', `hyper' or `alt'.  They work as the first key
and after any prefix."
  :type '(alist :key-type character
                :value-type (repeat (choice (const control) (const meta)
                                            (const shift) (const super)
                                            (const hyper) (const alt))))
  :group 'komet)

(defcustom komet-literal-key ?\s
  "Key that makes the next key literal, once a prefix has been typed."
  :type 'character
  :group 'komet)

(defcustom komet-literal-preferences nil
  "Prefixes below which the plain key beats the Control key.
Each element is (PREFIX . KEYS): PREFIX is a key description, and the
rule applies to every sequence that starts with it.  KEYS is a list of
characters, or t for all keys.  Nil means Control is always preferred
when it is bound.  Add the prefixes whose plain keys you use more
often, for example:

  \\='((\"C-x\" ?b ?k ?o ?u ?z)
    (\"C-h\" . t))

SPC always forces the plain key for one key, whatever this list says."
  :type '(alist :key-type string
                :value-type (choice (const :tag "All keys" t)
                                    (repeat character)))
  :group 'komet)

(defcustom komet-backspace-keys '(127 backspace)
  "Keys that go back one step.  Going back from the start cancels."
  :type '(repeat (choice character symbol))
  :group 'komet)

(defcustom komet-cancel-keys '(?\C-g 27 escape)
  "Keys that cancel Komet."
  :type '(repeat (choice character symbol))
  :group 'komet)

(defcustom komet-describe-key ??
  "Key that describes the bindings below the prefix typed so far.
It only acts after at least one key has been typed."
  :type 'character
  :group 'komet)

(defcustom komet-popup-delay 0.4
  "Seconds to wait before showing the bindings below the current prefix.
Nil disables the popup."
  :type '(choice (const :tag "Disabled" nil) number)
  :group 'komet)

(defcustom komet-fallback-display t
  "Non-nil means list the bindings in the echo area without `which-key'."
  :type 'boolean
  :group 'komet)

(defcustom komet-lookup-function #'key-binding
  "Function taking a key vector and returning its binding, or nil."
  :type 'function
  :group 'komet)

;;;; Resolver

(cl-defstruct (komet--state (:constructor komet--state-create)
                            (:copier nil))
  (seq [])    ; vector of events resolved so far
  (mods nil)) ; nil, `literal', or a list of modifiers for the next key

(defun komet--lookup (keys)
  "Return the binding of KEYS through `komet-lookup-function'."
  (funcall komet-lookup-function keys))

(defun komet--ctrl-event (ev)
  "Return the Control version of EV, or nil if it would be an alias.
Lowercase letters and digits are always converted.  Other characters are
converted unless the result aliases another key: `@' is C-SPC and `['
is ESC, so neither is ever produced implicitly."
  (and (integerp ev)
       (let ((ctl (ignore-errors (event-convert-list (list 'control ev)))))
         (and ctl
              (or (<= ?a ev ?z) (<= ?0 ev ?9) (> ctl 27))
              ctl))))

(defun komet--literal-preferred-p (seq ev)
  "Return non-nil if `komet-literal-preferences' make EV literal after SEQ."
  (cl-some
   (lambda (entry)
     (let ((prefix (key-parse (car entry))))
       (and (equal (seq-take seq (length prefix)) prefix)
            (or (eq (cdr entry) t) (memq ev (cdr entry))))))
   komet-literal-preferences))

(defun komet--resolve-key (seq ev lookup)
  "Resolve EV, typed without a modifier after SEQ.
LOOKUP is a function from key vectors to bindings.  A key listed in
`komet-literal-preferences' wins only when it is itself bound, so an
unbound plain key still falls back to Control."
  (let ((ctl (komet--ctrl-event ev)))
    (cond ((null ctl) ev)
          ((and (komet--literal-preferred-p seq ev)
                (funcall lookup (vconcat seq (vector ev))))
           ev)
          ((funcall lookup (vconcat seq (vector ctl))) ctl)
          (t ev))))

(defun komet--resolve-leader (prefix ev lookup)
  "Resolve EV, typed right after the leader PREFIX.
The plain key wins; Control is only a fallback for an unbound plain key."
  (let ((ctl (komet--ctrl-event ev)))
    (if (and ctl
             (not (funcall lookup (vconcat prefix (vector ev))))
             (funcall lookup (vconcat prefix (vector ctl))))
        ctl
      ev)))

(defun komet--step (state ev lookup)
  "Return the state after key EV is typed in STATE.
LOOKUP is a function from key vectors to bindings."
  (let* ((seq (komet--state-seq state))
         (mods (komet--state-mods state))
         (leader (and komet-leader-prefix (key-parse komet-leader-prefix))))
    (cond
     ((eq mods 'literal)
      (komet--state-create :seq (vconcat seq (vector ev))))
     ((consp mods)
      (komet--state-create
       :seq (vconcat seq (vector
                          (or (ignore-errors
                                (event-convert-list (append mods (list ev))))
                              ev)))))
     ((assq ev komet-modifier-keys)
      (komet--state-create :seq seq
                           :mods (cdr (assq ev komet-modifier-keys))))
     ((and (zerop (length seq)) (assq ev komet-prefix-keys))
      (komet--state-create
       :seq (key-parse (cdr (assq ev komet-prefix-keys)))))
     ((and (> (length seq) 0) (eql ev komet-literal-key))
      (komet--state-create :seq seq :mods 'literal))
     (t
      (let* ((first (zerop (length seq)))
             (prefix (if first (or leader []) seq))
             (key (if first
                      (komet--resolve-leader prefix ev lookup)
                    (komet--resolve-key prefix ev lookup))))
        (komet--state-create :seq (vconcat prefix (vector key))))))))

(defun komet--status (state &optional lookup)
  "Return what STATE is waiting for.
One of `pending' (more input needed, no binding to check yet), `prefix'
\(the keys so far are a prefix key), `done' (they are a complete binding)
or `undefined'.  LOOKUP defaults to `komet--lookup'."
  (let ((seq (komet--state-seq state)))
    (if (or (komet--state-mods state) (zerop (length seq)))
        'pending
      (let ((binding (funcall (or lookup #'komet--lookup) seq)))
        (cond ((null binding) 'undefined)
              ((keymapp binding) 'prefix)
              (t 'done))))))

;;;; Prompt and popup

(defvar komet--popup-kind nil
  "What is currently shown for the popup: `which-key', `fallback' or nil.")

(defun komet--mods-description (mods)
  "Return the display prefix for the modifier list MODS."
  (mapconcat (lambda (m)
               (pcase m
                 ('control "C-") ('meta "M-") ('shift "S-")
                 ('super "s-") ('hyper "H-") ('alt "A-")))
             mods ""))

(defun komet--initial-prompt ()
  "Return the prompt shown before any key has been typed."
  (concat
   "Komet:"
   (mapconcat (lambda (e) (format " %s=%s" (key-description (vector (car e)))
                                  (cdr e)))
              komet-prefix-keys "")
   (mapconcat (lambda (e) (format " %s=%s" (key-description (vector (car e)))
                                  (komet--mods-description (cdr e))))
              komet-modifier-keys "")
   (and komet-leader-prefix (format " other=%s" komet-leader-prefix))))

(defun komet--prompt (state)
  "Return the echo-area prompt for STATE."
  (let ((seq (komet--state-seq state))
        (mods (komet--state-mods state)))
    (if (and (zerop (length seq)) (null mods))
        (komet--initial-prompt)
      (concat "Komet: "
              (and (> (length seq) 0) (concat (key-description seq) " "))
              (cond ((eq mods 'literal) "(literal) ")
                    ((consp mods) (komet--mods-description mods)))))))

(defun komet--popup-keys (state)
  "Return the key vector whose bindings should be listed for STATE, or nil."
  (unless (komet--state-mods state)
    (let ((seq (komet--state-seq state)))
      (if (zerop (length seq))
          (and komet-leader-prefix (key-parse komet-leader-prefix))
        seq))))

(defun komet--keymap-at (keys)
  "Return the keymap bound to the key vector KEYS, or nil."
  (let ((binding (komet--lookup keys)))
    (and (keymapp binding) (indirect-function binding))))

(defun komet--candidates (km)
  "Return a sorted list of (KEY . NAME) for the bindings in keymap KM."
  (let (items)
    (map-keymap
     (lambda (ev b)
       (let ((name (cond ((keymapp b) "+prefix")
                         ((and b (symbolp b) (not (eq b 'undefined)))
                          (symbol-name b)))))
         (when (and name
                    (or (integerp ev)
                        (and (symbolp ev)
                             (not (memq ev '(remap menu-bar tool-bar
                                                   tab-bar t))))))
           (push (cons (key-description (vector ev)) name) items))))
     km)
    (sort items (lambda (a b) (string< (car a) (car b))))))

(defun komet--fallback-text (km title)
  "Return an echo-area listing of keymap KM under TITLE."
  (let* ((items (komet--candidates km))
         (shown (seq-take items 40)))
    (concat title ": "
            (mapconcat (lambda (c) (format "%s %s" (car c) (cdr c))) shown "  ")
            (and (> (length items) 40) "  ..."))))

(defun komet--popup-show (km title)
  "Show the bindings of keymap KM under TITLE."
  (cond
   ((and (bound-and-true-p which-key-mode)
         (fboundp 'which-key--create-buffer-and-show)
         ;; No public which-key API shows an arbitrary keymap; if its
         ;; internals change, fall through to the echo-area listing.
         (ignore-errors
           (which-key--create-buffer-and-show nil km nil title)
           t))
    (setq komet--popup-kind 'which-key))
   (komet-fallback-display
    (let ((message-log-max nil))
      (message "%s" (komet--fallback-text km title)))
    (setq komet--popup-kind 'fallback))))

(defun komet--popup-hide ()
  "Hide whatever `komet--popup-show' displayed."
  (pcase komet--popup-kind
    ('which-key
     (when (fboundp 'which-key--hide-popup)
       (ignore-errors (which-key--hide-popup))))
    ('fallback (message nil)))
  (setq komet--popup-kind nil))

(defun komet--read-event (state)
  "Read one key for STATE, showing the popup if the user waits."
  (let* ((keys (komet--popup-keys state))
         ;; Resolve the keymap now: a timer may run in another buffer.
         (km (and keys komet-popup-delay (komet--keymap-at keys)))
         (title (and keys (format "Komet: %s" (key-description keys))))
         (timer (and km (run-with-timer komet-popup-delay nil
                                        #'komet--popup-show km title))))
    (unwind-protect
        ;; `read-key' returns a list for mouse events; ignore those.
        (cl-loop do (let ((ev (read-key (komet--prompt state))))
                      (when (or (integerp ev) (symbolp ev))
                        (cl-return ev))))
      (when timer (cancel-timer timer))
      (komet--popup-hide))))

;;;; Commands

(defun komet--execute (keys arg)
  "Run the key vector KEYS with prefix argument ARG."
  ;; Transparent to `last-command': the replayed command sees the one
  ;; that ran before Komet.
  (setq prefix-arg arg
        unread-command-events (append keys unread-command-events)
        this-command last-command))

(defun komet--run (initial-seq)
  "Read a key sequence starting from the key vector INITIAL-SEQ, then run it."
  (let* ((arg current-prefix-arg)
         (state (komet--state-create :seq initial-seq))
         (history nil)
         (status (komet--status state #'komet--lookup)))
    (when (eq status 'undefined)
      (user-error "Komet: %s is undefined" (key-description initial-seq)))
    (catch 'komet-abort
      (while (memq status '(pending prefix))
        (let ((ev (komet--read-event state)))
          (cond
           ((memq ev komet-cancel-keys) (keyboard-quit))
           ((memq ev komet-backspace-keys)
            (if history
                (setq state (pop history))
              (keyboard-quit)))
           ((and (eql ev komet-describe-key)
                 (null (komet--state-mods state))
                 (> (length (komet--state-seq state)) 0))
            (describe-bindings (komet--state-seq state))
            (throw 'komet-abort nil))
           (t
            (let ((next (komet--step state ev #'komet--lookup)))
              (if (eq (komet--status next #'komet--lookup) 'undefined)
                  (progn
                    (message "Komet: %s is undefined"
                             (key-description (komet--state-seq next)))
                    ;; Let the message be seen, but never delay a macro.
                    (unless (or executing-kbd-macro noninteractive)
                      (sit-for 0.5)))
                (push state history)
                (setq state next))))))
        (setq status (komet--status state #'komet--lookup)))
      (komet--execute (komet--state-seq state) arg))))

;;;###autoload
(defun komet ()
  "Read a key sequence without modifier keys, then run it.
See the Commentary of komet.el for the rules.  A prefix argument given
before this command is passed on to the command that is run."
  (interactive)
  (komet--run []))

;;;###autoload
(defmacro komet-define-entry (name prefix &optional doc)
  "Define the command NAME that starts Komet below key PREFIX.
PREFIX is a key description such as \"C-x\".  Optional DOC is the
docstring.  For example, (komet-define-entry komet-ctl-x \"C-x\")
makes `komet-ctl-x' read keys as if C-x had been typed already."
  (declare (indent defun) (doc-string 3))
  `(defun ,name ()
     ,(or doc (format "Start Komet below the key prefix %s." prefix))
     (interactive)
     (komet--run (key-parse ,prefix))))

(provide 'komet)
;;; komet.el ends here
