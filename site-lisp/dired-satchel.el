;;; dired-satchel.el --- Persistent file-operation queue for Dired -*- lexical-binding: t -*-

;;; Commentary:

;; `dired-satchel' packs files from Dired buffers into a satchel, then
;; copies/moves them, or flags them for deletion, through a persistent
;; queue.
;;
;; Queue model
;; -----------
;; `satchel-queue-file' is the single source of truth; the in-memory
;; `satchel--script-ops' mirrors it.  Every change is saved immediately
;; and atomically (temporary file + rename).  Each operation is
;;   copy    copy files into a destination
;;   move    move files into a destination
;;   delete  delete files (or trash them)
;; and has one of four states:
;;   waiting  new or shelved; skipped by the executor
;;   pending  released; run when its turn comes
;;   running  executing (at most one)
;;   failed   the last attempt failed; the executor stopped
;;
;; New operations are `waiting'.  In the preview, `x' confirms, promotes
;; every waiting op to pending and starts the executor if idle; `C-u x'
;; releases only the op at point.  Later pending ops are picked up by the
;; same round.  `h' toggles waiting/pending (a failed op returns to
;; waiting).  Success removes the op; failure marks it failed and stops
;; the round, leaving the other pending ops alone.  `r' retries a failed
;; op.  Startup never auto-runs: a persisted `running' op is downgraded
;; to `pending'.
;;
;; Execution
;; ---------
;; Each op's bash program (`set -xeuo pipefail') is written to a
;; throwaway temporary script, run by `make-process', and deleted when the
;; process ends.  (Passing it to `bash -c' instead would hit Linux's
;; ~128 KB per-argument limit on large batches.)  Output is appended to
;; `*satchel-execute*' under a per-op heading.
;; Commands are generated when the op starts: same-filesystem moves use
;; `mv'; other moves/copies use rsync (with `--remove-source-files' and
;; an empty-directory prune for moves).  Non-POSIX destinations get
;; `satchel-rsync-flags-nonposix'; `delete-by-moving-to-trash' selects a
;; trash command.  Every command is idempotent, and file names always go
;; through `shell-quote-argument'.
;;
;; Before starting, the executor requires the destination to still be a
;; directory, checks the sources, and repeats the paste checks.  A
;; failed check marks the op failed.  A move retried after an attempt
;; may treat a source that is already gone (but whose target exists) as
;; moved; a first attempt still requires every source.
;;
;; Persistence and startup
;; -----------------------
;; The queue file is versioned and replaced atomically; a bad or unknown
;; version is never overwritten.  New files store an explicit
;; `:attempted' flag together with `running', so a retry can recognize a
;; partially completed move; a missing key in older files is inferred
;; from `running'/`failed'.  `M-x satchel-queue-reload' re-reads the file
;; after it has been repaired.  The stash is session-only; queue marks
;; are derived from the queue on load.
;;
;; Only one Emacs runs the executor at a time, using a pid lock next to
;; the queue file; stale locks are taken over.  The lock does not
;; serialize queue *editing*: edits are not merged, so use one Emacs.
;; If Emacs is SIGKILLed, its child process group may survive; after
;; such a crash avoid immediately re-running the same operations.
;;
;; While the executor runs, every non-running op remains editable
;; (delete/reorder/retarget/toggle/add); the running op's files,
;; destination and position are fixed.  Packing, cutting, pasting and
;; unpacking remain available.  A queued move/delete file cannot be
;; packed or flagged again.  Unmarking removes a file from the stash and
;; queue; files of the running op are ignored and their marks repainted.
;;
;; Progress
;; --------
;; With `--info=progress2', the executor parses rsync's overall progress
;; line and shows percent/rate in the preview's Status column.  `TAB' or
;; `RET' expands the operation inline; ETA/transferred amount, files,
;; status, error and the command update with the same refresh.  The
;; command is generated when expanded and refreshed if the operation's
;; files or destination change.  Only progress2 is parsed: `--progress'
;; or no progress flag leaves the status at plain `running', because
;; per-file percentages are not overall progress.  Progress2 may bounce
;; while rsync scans due to incremental recursion.  Progress is
;; runtime-only and never persisted.  Same-filesystem `mv' and deletes
;; have no progress.
;;
;; Preview
;; -------
;; `satchel-preview-open' (the transient's "s") shows the queue.  Keys:
;;   j/k move; J/K reorder (running fixed); d remove; R retarget;
;;   TAB/RET expand/collapse (files/status/progress/error/command);
;;   C-c C-y copy the command; x release+execute; h toggle
;;   waiting/pending; r retry failed; S stop after current; C-c C-k kill
;;   current (op becomes pending); C clear queue.
;; Removing an op never touches files; unreferenced files lose their
;; marks.  `satchel-script-progress' shows counts or jumps to live
;; output.
;;
;; Satchel keys (mirroring Yazi's task queue):
;;   y copy; x cut; p paste one operation per file; P paste merged
;;   (one copy and/or move operation); Y empty satchel; d flag deletion;
;;   v transient menu (progress/preview/execute/clear).  In stock Dired
;;   `P' is `dired-do-print'; rebinding it shadows printing.
;;
;; Packed files show `y'/`x', deletions `D'; in the queue they keep the
;; character but use the queued faces.  The satchel accumulates across
;; directories; packing again with the other key switches its kind.
;; Only plain `*' marks are collected.  `.' and `..' are refused.
;;
;; Suggested bindings:
;;   (:map dired-mode-map
;;         ("y" . satchel-pack) ("x" . satchel-cut)
;;         ("Y" . satchel-unpack) ("p" . satchel-action-paste)
;;         ("P" . satchel-action-paste-merged)
;;         ("d" . satchel-action-flag-deletion)
;;         ("v" . satchel-transient))

;;; Code:

(require 'dired)
(require 'transient)
(require 'tabulated-list)
(require 'hl-line)
(require 'cl-lib)
(require 'seq)
(require 'pcase)
(require 'subr-x)
;; `notifications' needs D-Bus; builds without it (macOS, Windows) must
;; still be able to load this file.
(require 'notifications nil t)

(declare-function notifications-notify "notifications")
(declare-function evil-make-overriding-map "evil-core")

(defgroup dired-satchel nil
  "Persistent Dired file-operation queue."
  :group 'dired)

;; ---------------------------------------------------------------------
;; Customizable state
;; ---------------------------------------------------------------------

(defcustom satchel-queue-file
  (expand-file-name "dired-satchel-queue.eld"
                    (if (boundp 'my-emacs-cache-dir)
                        my-emacs-cache-dir
                      user-emacs-directory))
  "File where the satchel queue is persisted.
This file is the single source of truth for the queue; the in-memory
`satchel--script-ops' is only a mirror.  It is Lisp data, written with
`prin1' and read with `read', and is replaced atomically on every
change."
  :type 'file
  :group 'dired-satchel)

(defcustom satchel-copy-marker-char ?y
  "Marker character for files packed in the satchel to be copied.
A pasted file keeps this character; its queued state is shown with
`satchel-queued-mark-face' instead."
  :type 'character
  :group 'dired-satchel)

(defcustom satchel-cut-marker-char ?x
  "Marker character for files packed in the satchel to be moved.
A pasted file keeps this character; its queued state is shown with
`satchel-queued-mark-face' instead."
  :type 'character
  :group 'dired-satchel)

(defface satchel-queued-mark-face
  '((t :inherit font-lock-function-name-face :weight bold))
  "Face for the mark of a satchel operation waiting for the executor.
Packed files use `dired-mark-face' instead.  The foreground is inherited
from `font-lock-function-name-face', so it follows the active theme;
change the Inherit attribute to use another theme face."
  :group 'dired-satchel)

(defface satchel-queued-file-face
  '((t :inherit satchel-queued-mark-face))
  "Face for the file name of a satchel operation waiting for the executor.
Applied with an overlay, so Dired's font-lock cannot replace it; it
inherits `satchel-queued-mark-face' by default."
  :group 'dired-satchel)

(defcustom satchel-rsync-flags "-avh --info=progress2 --partial"
  "Rsync flags for copying and moving files onto POSIX filesystems.
`--info=progress2' prints one overall progress line instead of one per
file (needs rsync 3.1+).  The queue preview parses only
`--info=progress2'; with `--progress' (or no progress flag) it shows
plain `running' instead of treating per-file percentages as overall
operation progress."
  :type 'string
  :group 'dired-satchel)

(defcustom satchel-rsync-flags-nonposix
  "-rltDvh --no-perms --no-owner --no-group --modify-window=1 --info=progress2 --partial"
  "Rsync flags used when the destination is on a non-POSIX filesystem.
FAT/exFAT/NTFS cannot store permissions or ownership, so `-a' would make
rsync fail with exit code 23 and abort the script.  `--modify-window=1'
absorbs the 2-second timestamp granularity of FAT."
  :type 'string
  :group 'dired-satchel)

(defcustom satchel-nonposix-fs-types
  '("msdos" "vfat" "exfat" "ntfs" "ntfs3" "fuseblk")
  "Filesystem types that use `satchel-rsync-flags-nonposix'.
Types are as printed by `stat -f -c %T'.  `fuseblk' is what ntfs-3g
reports, but it can also be another FUSE block filesystem; remove it if
that bites."
  :type '(repeat string)
  :group 'dired-satchel)

(defcustom satchel-trash-command nil
  "Shell command prefix used to trash a file in generated commands.
Only used when `delete-by-moving-to-trash' is non-nil.  The quoted file
name is appended.  If nil, `gio trash --' or `trash-put --' is used,
whichever is installed."
  :type '(choice (const :tag "Auto-detect" nil) string)
  :group 'dired-satchel)

(defcustom satchel-notify-on-finish t
  "Show a desktop notification when a satchel queue round finishes.
When non-nil, call `notifications-notify' (D-Bus) once per round,
whether it finished cleanly or stopped on a failure."
  :type 'boolean
  :group 'dired-satchel)

(defcustom satchel-notify-persistent-threshold 60
  "Runtime threshold, in seconds, for persistent finish notifications.
Rounds at or above this duration get a persistent notification (stays
until dismissed).  Shorter rounds get a normal, auto-expiring one (see
`satchel-notify-short-timeout')."
  :type 'number
  :group 'dired-satchel)

(defcustom satchel-notify-short-timeout 3000
  "Timeout, in milliseconds, for short finish notifications.
Used when the round was shorter than `satchel-notify-persistent-threshold'
seconds.  Passed straight to `notifications-notify' as :timeout."
  :type 'integer
  :group 'dired-satchel)

(defvar satchel-stash nil
  "Alist of (FILE . KIND) for the files packed into the satchel.
FILE is an absolute file name; KIND is `copy' or `cut'.  This is
session-local and deliberately not persisted.")

(defconst satchel--execute-buffer "*satchel-execute*"
  "Name of the buffer that receives operation output.")

(defconst satchel--preview-buffer "*satchel-preview*"
  "Name of the buffer that lists the queued satchel operations.")

;; The queue state lives here, before the mark painting code, because
;; `satchel--queued-file-set' needs it.  The persistence code follows the
;; persistent-mark section.

(cl-defstruct (satchel-op (:constructor satchel-op-create)
                          (:copier satchel-op-copy))
  "One entry in the satchel queue.
ID is a positive integer, unique within the queue.  TYPE is `copy',
`move' or `delete'.  FILES is the list of absolute file names involved
\(a single element for `delete').  DEST is the destination directory
for `copy'/`move', nil for `delete'.  STATUS is `waiting', `pending',
`running' or `failed'.  ERROR is a human-readable failure reason, or nil.
ATTEMPTED is non-nil once an attempt to run the operation has started;
it is persisted when non-nil so a retry can tell a partially completed
move from a first attempt.  PROGRESS is a runtime-only plist describing
the current rsync transfer (see `satchel--executor-update-progress');
it is never persisted."
  (id 0)
  type
  files
  dest
  (status 'waiting)
  error
  attempted
  progress)

(defvar satchel--script-ops nil
  "Mirror of the persisted queue, as a list of `satchel-op' structs.
The file in `satchel-queue-file' is the source of truth; this list is
kept in the same order and saved after every change.")

(defvar satchel--next-id 1
  "Next operation id to assign.
Persisted in the queue file so ids stay unique across sessions.")

(defvar satchel--queue-loaded nil
  "Non-nil once the queue file has been read (successfully or not).")

(defvar satchel--queue-load-failure nil
  "Non-nil if the queue file exists but could not be loaded.
Holds a human-readable reason.  While this is non-nil, saving is
refused so that an unknown or corrupt queue file is never overwritten.")

(defconst satchel--queue-version 1
  "Version of the queue file format written by this file.")

;; Executor state.  Whether an operation is really running is always
;; derived from the live process (see `satchel--script-running-p'); the
;; variables below only describe the current round.

(defvar satchel--executor-stop-requested nil
  "Non-nil when the executor should stop after the current operation.")

(defvar satchel--script-start-time nil
  "Time the current queue round started, or nil when no round is active.
Used both as the round's total-duration clock and as the \"a round is
in progress\" flag.")

(defvar satchel--round-successes 0
  "Number of operations successfully completed in the current round.")

(defvar satchel--round-failure nil
  "Cons of (OPERATION . REASON) for the failure that stopped this round.")

(defvar satchel--round-killed nil
  "Non-nil when the current round was stopped by killing an operation.")

(defvar satchel--round-save-error nil
  "Non-nil if the round stopped because the queue could not be saved.
Holds a human-readable message.  This is distinct from an operation
failure: the operation may have succeeded (or been killed) even though
its new state could not be persisted.")

;; ---------------------------------------------------------------------
;; Persistent marks (survive buffer recreation, e.g. tab switches)
;; ---------------------------------------------------------------------

(defvar satchel-persistent-marks (make-hash-table :test 'equal)
  "Map of absolute file name -> stored Dired marker character.
This is the *stored* state (packed kind or deletion flag).  A queued
file keeps the same character and gets queued mark/file-name overlays
with `satchel-queued-mark-face'/`satchel-queued-file-face'; see
`satchel--make-overlay'.  Used to redraw pack/delete/queued marks after
a Dired buffer is recreated, e.g. via `find-alternate-file' when
switching tabs.  Queued marks are rebuilt from the queue on load.")

(defconst satchel--goto-threshold 40
  "Up to this many files, locate marks with `dired-goto-file'.
Above it, one scan of the buffer is cheaper.")

(defun satchel--record-mark (file char)
  "Remember CHAR as the stored mark of FILE."
  (puthash (expand-file-name file) char satchel-persistent-marks))

(defun satchel--forget-mark (file)
  "Forget the stored mark of FILE."
  (remhash (expand-file-name file) satchel-persistent-marks))

(defun satchel--set (list)
  "Return an `equal' hash set containing the elements of LIST."
  (let ((set (make-hash-table :test 'equal :size (length list))))
    (dolist (item list set)
      (puthash item t set))))

(defun satchel--queued-file-set ()
  "Return a hash set of the files referenced by the queue."
  (let ((set (make-hash-table :test 'equal)))
    (dolist (op satchel--script-ops)
      (dolist (file (satchel-op-files op))
        (puthash file t set)))
    set))

(defun satchel--queued-mark-p (file char queued)
  "Return non-nil if FILE's mark CHAR denotes a queued operation.
A file is queued when it is waiting for the executor and is no longer
packed in the satchel.  QUEUED is the hash set returned by
`satchel--queued-file-set'."
  (and (not (eq char ?\s))
       (not (eq char dired-del-marker))
       (gethash file queued)
       (not (assoc file satchel-stash))))

(defun satchel--filename-bounds (bol)
  "Return (START . END) of the file name on the Dired line at BOL.
END is the end of the line, matching what Dired's own flagged/marked
file-name highlighting covers (including a symlink's \" -> target\")."
  (save-excursion
    (goto-char bol)
    (when (ignore-errors (dired-move-to-filename))
      (cons (point) (line-end-position)))))

(defun satchel--make-overlay (file beg end face)
  "Create a satchel overlay for FILE from BEG to END, displaying FACE.
The overlay is tagged so it can be removed by line or by file, and
`evaporate' keeps it from lingering when its text is deleted."
  (let ((ov (make-overlay beg end)))
    (overlay-put ov 'satchel t)
    (overlay-put ov 'satchel-file file)
    (overlay-put ov 'evaporate t)
    (overlay-put ov 'face face)
    ov))

(defun satchel--scan-lines (fn)
  "Call FN with the file name and line start of every file line.
Point is restored around FN, so FN may move it (for example by calling
`dired-mark').  Lines without a file, such as subdirectory headers, are
skipped."
  (save-excursion
    (goto-char (point-min))
    (while (not (eobp))
      (let ((bol (line-beginning-position))
            (file (dired-get-filename nil t)))
        (when file
          (funcall fn file bol))
        (goto-char bol)
        (forward-line 1)))))

(defun satchel--listed-files (table)
  "Return (FILE . VALUE) pairs from TABLE whose directory is listed here."
  (let ((dirs (satchel--set (mapcar #'car dired-subdir-alist)))
        todo)
    (maphash (lambda (file value)
               (when (gethash (file-name-directory file) dirs)
                 (push (cons file value) todo)))
             table)
    todo))

(defun satchel--map-listed (table fn)
  "Call FN with FILE, VALUE and line start for TABLE entries listed here.
TABLE maps absolute file names to values.  A few files are located with
`dired-goto-file'; many are handled in a single scan.  FN may move
point; point is restored."
  (save-excursion
    (let ((todo (satchel--listed-files table)))
      (when todo
        (if (<= (length todo) satchel--goto-threshold)
            (dolist (entry todo)
              (when (dired-goto-file (car entry))
                (funcall fn (car entry) (cdr entry)
                         (line-beginning-position))))
          (satchel--scan-lines
           (lambda (file bol)
             (when-let* ((value (gethash file table)))
               (funcall fn file value bol)))))))))

(defun satchel--mark-line (file char queued)
  "Mark the current Dired line for FILE with CHAR, then paint its state.
QUEUED is the hash set returned by `satchel--queued-file-set'."
  (let ((inhibit-read-only t)
        (bol (line-beginning-position))
        (is-queued (satchel--queued-mark-p file char queued))
        (dired-marker-char char))
    ;; Overlays are used instead of a text face because Dired's font-lock
    ;; would replace a text face on the next redisplay or after
    ;; `revert-buffer'; overlay faces take precedence over font-lock.
    (remove-overlays bol (line-end-position) 'satchel t)
    (dired-mark 1)
    (when is-queued
      (satchel--make-overlay file bol (1+ bol) 'satchel-queued-mark-face)
      (when-let* ((bounds (satchel--filename-bounds bol)))
        (satchel--make-overlay file (car bounds) (cdr bounds)
                               'satchel-queued-file-face)))))

(defun satchel--paint (table &optional queued)
  "Apply TABLE (hash: absolute file -> stored marker char) to this buffer.
A char of SPC clears the mark.  QUEUED, when given, is the hash set
returned by `satchel--queued-file-set'.  This calls `dired-mark'
directly (with `dired-marker-char' bound) rather than `dired-unmark', so
it never triggers `satchel--sync-after-unmark'."
  (when (and (derived-mode-p 'dired-mode)
             (> (hash-table-count table) 0))
    (let ((queued (or queued (satchel--queued-file-set))))
      (satchel--map-listed
       table
       (lambda (file char _bol)
         (satchel--mark-line file char queued))))))

(defun satchel--paint-in-all-buffers (table)
  "Apply TABLE (hash: absolute file -> stored marker char) to every buffer."
  (when (> (hash-table-count table) 0)
    (let ((queued (satchel--queued-file-set)))
      (dolist (buf (buffer-list))
        (with-current-buffer buf
          (satchel--paint table queued))))))

(defun satchel--mark-in-all-buffers (files char)
  "Apply CHAR as the mark of every file in FILES in every Dired buffer."
  (when files
    (let ((table (make-hash-table :test 'equal :size (length files))))
      (dolist (f files) (puthash f char table))
      (satchel--paint-in-all-buffers table))))

(defun satchel-restore-persistent-marks ()
  "Redraw the mark characters in `satchel-persistent-marks' here.
Only files in the current Dired buffer are considered.  Meant for
`dired-after-readin-hook'."
  (satchel--paint satchel-persistent-marks))

(defun satchel-refresh-marks ()
  "Redraw every satchel mark in every Dired buffer.
Useful after external changes, or as a manual fallback if a Dired
buffer looks stale.  `revert-buffer' should not be needed for this."
  (interactive)
  (satchel--paint-in-all-buffers satchel-persistent-marks)
  (message "Satchel marks refreshed"))

(add-hook 'dired-after-readin-hook #'satchel-restore-persistent-marks)

;; ---------------------------------------------------------------------
;; Queue persistence
;; ---------------------------------------------------------------------

(defun satchel--queue-file ()
  "Return the absolute name of the persisted queue file."
  (expand-file-name satchel-queue-file))

(defun satchel--queue-writable ()
  "Signal a `user-error' if the queue file must not be overwritten.
This happens after a load failure (for example an unknown file
version), so a newer or damaged queue file is never clobbered."
  (when satchel--queue-load-failure
    (user-error "Satchel queue is read-only: %s" satchel--queue-load-failure)))

(defun satchel--op-to-plist (op)
  "Return OP as a plist for persistence.
New files always carry an explicit `:attempted' value.  A missing key
is therefore only possible in older files; see `satchel--op-from-plist'.
Old readers ignore the extra key."
  (list :id (satchel-op-id op)
        :type (satchel-op-type op)
        :files (copy-sequence (satchel-op-files op))
        :dest (satchel-op-dest op)
        :status (satchel-op-status op)
        :error (satchel-op-error op)
        :attempted (and (satchel-op-attempted op) t)))

(defun satchel--op-from-plist (plist)
  "Return a `satchel-op' built from PLIST.
Signal an error if PLIST is not a valid persisted operation."
  (unless (listp plist)
    (error "Invalid satchel operation entry: %S" plist))
  (let* ((attempted-cell (plist-member plist :attempted))
         (id (plist-get plist :id))
         (type (plist-get plist :type))
         (files (plist-get plist :files))
         (dest (plist-get plist :dest))
         (status (plist-get plist :status))
         (error (plist-get plist :error))
         (attempted (plist-get plist :attempted)))
    (unless (and (integerp id) (> id 0))
      (error "Invalid satchel operation id: %S" id))
    (unless (memq type '(copy move delete))
      (error "Invalid satchel operation type: %S" type))
    (unless (and (consp files) (cl-every #'stringp files))
      (error "Invalid satchel operation files: %S" files))
    (when (and (eq type 'delete) (/= (length files) 1))
      (error "Delete operation must have exactly one file: %S" plist))
    (unless (memq status '(waiting pending running failed))
      (error "Invalid satchel operation status: %S" status))
    (when (and (memq type '(copy move)) (not (stringp dest)))
      (error "Satchel operation has no destination: %S" plist))
    (when (and error (not (stringp error)))
      (error "Invalid satchel operation error: %S" error))
    (when (and attempted-cell (not (memq attempted '(nil t))))
      (error "Invalid satchel operation attempted flag: %S" attempted))
    (satchel-op-create
     :id id
     :type type
     :files (mapcar #'expand-file-name files)
     :dest (and dest (file-name-as-directory (expand-file-name dest)))
     ;; The process died with the previous Emacs: let the user run it
     ;; again explicitly, but keep the executor idle at startup.
     :status (if (eq status 'running) 'pending status)
     :error (and (eq status 'failed) error)
     ;; New files always carry the key, including an explicit nil.  A
     ;; missing key means an older file: there, `running'/`failed' is
     ;; the fallback evidence that the operation was started.
     :attempted (if attempted-cell
                    (and attempted t)
                  (and (memq status '(running failed)) t)))))

(defun satchel--queue-data ()
  "Return the queue as a plist ready for `prin1'."
  (list :version satchel--queue-version
        :next-id satchel--next-id
        :ops (mapcar #'satchel--op-to-plist satchel--script-ops)))

(defun satchel--queue-save ()
  "Write the in-memory queue to `satchel-queue-file' atomically.
The data is written to a temporary file in the same directory and then
renamed over the real file, so an interrupted write cannot leave a
truncated queue behind."
  (satchel--queue-writable)
  (let* ((file (satchel--queue-file))
         (dir (file-name-directory file))
         (tmp nil))
    (make-directory dir t)
    (setq tmp (make-temp-file
               (expand-file-name ".dired-satchel-queue-" dir) nil ".eld"))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix)
                (print-length nil)
                (print-level nil)
                (print-circle nil)
                (print-escape-newlines nil))
            (with-temp-file tmp
              (prin1 (satchel--queue-data) (current-buffer))
              (insert "\n")))
          (rename-file tmp file t)
          (setq tmp nil))
      (when (and tmp (file-exists-p tmp))
        (ignore-errors (delete-file tmp))))))

(defun satchel--queue-apply-marks ()
  "Update persistent marks from the queue and clear stale ones.
Queue marks are (re)applied over the stored state, as they were when the
operation was created.  Marks of files that are no longer queued or
packed are cleared in every Dired buffer, so a reload cannot leave stale
marks behind."
  (dolist (op satchel--script-ops)
    (let ((char (pcase (satchel-op-type op)
                  ('delete dired-del-marker)
                  ('copy satchel-copy-marker-char)
                  ('move satchel-cut-marker-char))))
      (when char
        (dolist (file (satchel-op-files op))
          (satchel--record-mark file char)))))
  (let ((keep (satchel--queued-file-set))
        stale)
    (dolist (entry satchel-stash)
      (puthash (car entry) t keep))
    (maphash (lambda (file _char)
               (unless (gethash file keep)
                 (push file stale)))
             satchel-persistent-marks)
    (let ((paint (copy-hash-table satchel-persistent-marks)))
      (dolist (file stale)
        (remhash file satchel-persistent-marks)
        (puthash file ?\s paint))
      (satchel--paint-in-all-buffers paint))))

(defun satchel--queue-load ()
  "Load the queue from `satchel-queue-file'.
Signal a `user-error' for an unknown format version, and an error for
an unreadable file.  In both cases the in-memory queue is emptied and
`satchel--queue-load-failure' is set, so the file is never overwritten.
A `running' operation is downgraded to `pending'."
  (setq satchel--queue-load-failure nil)
  (let ((file (satchel--queue-file)))
    (if (not (file-exists-p file))
        (setq satchel--script-ops nil
              satchel--next-id 1)
      (condition-case err
          (with-temp-buffer
            (let ((coding-system-for-read 'utf-8-unix)
                  (read-circle nil))
              (insert-file-contents file)
              (goto-char (point-min))
              (let* ((data
                      (condition-case err
                          (read (current-buffer))
                        (end-of-file
                         (user-error "Malformed satchel queue file %s: unexpected end of file"
                                     (abbreviate-file-name file)))
                        (invalid-read-syntax
                         (user-error "Malformed satchel queue file %s: invalid Lisp syntax"
                                     (abbreviate-file-name file)))
                        (error
                         (user-error "Could not read satchel queue file %s: %s"
                                     (abbreviate-file-name file)
                                     (error-message-string err)))))
                     (version (and (listp data) (plist-get data :version))))
                (unless (equal version satchel--queue-version)
                  (user-error "Unsupported satchel queue version %S in %s (expected %d)"
                              version (abbreviate-file-name file)
                              satchel--queue-version))
                (let* ((ops (mapcar #'satchel--op-from-plist
                                    (plist-get data :ops)))
                       (ids (mapcar #'satchel-op-id ops))
                       (max-id (cl-loop for op in ops
                                        maximize (satchel-op-id op))))
                  (unless (= (length ids)
                             (length (cl-remove-duplicates ids :test #'equal)))
                    (user-error "Duplicate satchel operation id in %s"
                                (abbreviate-file-name file)))
                  (setq satchel--script-ops ops
                        satchel--next-id
                        (max (or (plist-get data :next-id) 1)
                             (1+ (or max-id 0))))))))
        (error
         (setq satchel--script-ops nil
               satchel--next-id 1
               satchel--queue-load-failure
               (if (eq (car err) 'user-error)
                   (error-message-string err)
                 (format "could not read %s: %s"
                         (abbreviate-file-name file)
                         (error-message-string err))))
         (signal (car err) (cdr err)))))
    (satchel--queue-apply-marks)))

(defun satchel--queue-ensure-loaded ()
  "Load the persisted queue once, warning instead of signalling on failure."
  (unless satchel--queue-loaded
    (setq satchel--queue-loaded t)
    (condition-case err
        (satchel--queue-load)
      (error
       (display-warning
        'dired-satchel
        (format "Could not load the satchel queue from %s: %s.  Queue edits are refused so the file is not overwritten; move or remove the file to start with an empty queue, or repair it and run `M-x satchel-queue-reload'."
                (abbreviate-file-name (satchel--queue-file))
                (error-message-string err))
        :error)))))

;; ---------------------------------------------------------------------
;; Single-instance lock (only needed while the executor runs)
;; ---------------------------------------------------------------------

(defun satchel--lock-file-name ()
  "Return the name of the executor lock file."
  (concat (satchel--queue-file) ".lock"))

(defun satchel--lock-read-pid ()
  "Return the pid recorded in the executor lock file, or nil."
  (let ((lock (satchel--lock-file-name)))
    (ignore-errors
      (when (file-exists-p lock)
        (with-temp-buffer
          (insert-file-contents lock)
          (goto-char (point-min))
          (let ((line (string-trim
                       (buffer-substring-no-properties
                        (point-min) (line-end-position)))))
            (and (string-match-p "\\`[0-9]+\\'" line)
                 (string-to-number line))))))))

(defun satchel--pid-alive-p (pid)
  "Return non-nil for a live PID.
Prefer `process-attributes'; fall back to /proc.  When neither is
available, assume the process is alive."
  (let ((attrs (ignore-errors
                 (and (fboundp 'process-attributes)
                      (process-attributes pid)))))
    (cond
     (attrs t)
     ((file-exists-p "/proc/self")
      (file-exists-p (format "/proc/%d" pid)))
     ;; No `process-attributes' and no /proc: stay conservative.
     (t (not (fboundp 'process-attributes))))))

(defun satchel--lock-fresh-p (lock)
  "Return non-nil if LOCK was modified less than ten seconds ago."
  (let ((attrs (ignore-errors (file-attributes lock))))
    (and attrs
         (ignore-errors
           (< (float-time
               (time-since (file-attribute-modification-time attrs)))
              10)))))

(defun satchel--lock-write (lock)
  "Create LOCK exclusively, recording this Emacs's pid."
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region (format "%d\n" (emacs-pid)) nil lock nil nil nil 'excl)))

(defun satchel--lock-acquire ()
  "Take the executor lock, or signal `user-error' if it is held.
A lock whose pid is gone is stale and is taken over.  The lock file is
created exclusively, so two Emacsen starting at once cannot both win."
  (let ((lock (satchel--lock-file-name)))
    (make-directory (file-name-directory lock) t)
    (condition-case err
        (satchel--lock-write lock)
      (file-already-exists
       (let ((pid (satchel--lock-read-pid)))
         (cond
          ((equal pid (emacs-pid))
           ;; Left behind by an earlier round in this Emacs: we already
           ;; own it, so just use it instead of reporting ourselves.
           nil)
          ((and pid (satchel--pid-alive-p pid))
           (user-error "Another Emacs (pid %d) holds the satchel executor lock %s"
                       pid (abbreviate-file-name lock)))
          ((and (null pid) (satchel--lock-fresh-p lock))
           ;; A just-created but still empty lock may belong to another
           ;; Emacs that is mid-write; stealing it could start two
           ;; executors.
           (user-error "Another Emacs appears to be starting the satchel executor (lock %s)"
                       (abbreviate-file-name lock)))
          (t
           ;; Stale lock: the owner is gone, so take it over.  Retry
           ;; once; another Emacs winning the race makes this fail.
           (ignore-errors (delete-file lock))
           (condition-case err
               (satchel--lock-write lock)
             (file-already-exists
              (user-error "Another Emacs took the satchel executor lock %s"
                          (abbreviate-file-name lock)))
             (error
              (user-error "Could not create the satchel executor lock %s: %s"
                          (abbreviate-file-name lock)
                          (error-message-string err))))))))
      (error
       (user-error "Could not create the satchel executor lock %s: %s"
                   (abbreviate-file-name lock)
                   (error-message-string err))))))

(defun satchel--lock-release ()
  "Release the executor lock if this Emacs owns it."
  (let ((lock (satchel--lock-file-name)))
    (when (and (file-exists-p lock)
               (equal (satchel--lock-read-pid) (emacs-pid)))
      (ignore-errors (delete-file lock)))))

;; ---------------------------------------------------------------------
;; Queue helpers and command building
;; ---------------------------------------------------------------------

(defun satchel--script-running-p ()
  "Return non-nil if an operation process is alive.
Computed from the process itself, so killing the buffer or the process
by hand can never leave a stale \"running\" flag behind."
  (let ((proc (get-buffer-process satchel--execute-buffer)))
    (and proc (process-live-p proc))))

(defun satchel--first-pending-op ()
  "Return the first operation whose status is `pending', or nil."
  (cl-find-if (lambda (op) (eq (satchel-op-status op) 'pending))
              satchel--script-ops))

(defun satchel--find-op (id)
  "Return the queued operation with ID, or nil."
  (cl-find-if (lambda (op) (equal (satchel-op-id op) id))
              satchel--script-ops))

(defun satchel--count-status (status)
  "Return the number of queued operations with STATUS."
  (cl-count status satchel--script-ops :key #'satchel-op-status :test #'eq))

(defun satchel--queue-summary ()
  "Return a one-line summary of the queue's status counts."
  (let ((total 0) (running 0) (pending 0) (waiting 0) (failed 0))
    (dolist (op satchel--script-ops)
      (cl-incf total)
      (pcase (satchel-op-status op)
        ('running (cl-incf running))
        ('pending (cl-incf pending))
        ('waiting (cl-incf waiting))
        ('failed  (cl-incf failed))))
    (if (zerop total)
        "queue empty"
      (format "%d op%s: %d running, %d pending, %d waiting, %d failed"
              total (if (= total 1) "" "s")
              running pending waiting failed))))

(defun satchel--running-files ()
  "Return a hash set of the files referenced by `running' operations."
  (let ((set (make-hash-table :test 'equal)))
    (dolist (op satchel--script-ops)
      (when (eq (satchel-op-status op) 'running)
        (dolist (f (satchel-op-files op))
          (puthash f t set))))
    set))

(defun satchel--sanitize-comment (text)
  "Return TEXT with every control character replaced by `?'.
File names may legally contain newlines and other control characters.
Written verbatim into a one-line heading, a newline would split the
heading and make the output confusing, so headings are always flattened
to a single harmless line."
  (replace-regexp-in-string "[[:cntrl:]\177]" "?" text t t))

(defun satchel--op-comment (op)
  "Return a one-line, control-character-free description of OP."
  (satchel--sanitize-comment
   (pcase (satchel-op-type op)
     ('copy (format "copy %d file(s) -> %s"
                    (length (satchel-op-files op)) (satchel-op-dest op)))
     ('move (format "move %d file(s) -> %s"
                    (length (satchel-op-files op)) (satchel-op-dest op)))
     ('delete (format "delete: %s" (car (satchel-op-files op)))))))

(defun satchel--trash-command ()
  "Return the trash command prefix if deletions should be trashed, else nil.
Non-nil only when `delete-by-moving-to-trash' is non-nil.  Signals a
`user-error' if trashing is wanted but no trash program can be found."
  (when delete-by-moving-to-trash
    (or satchel-trash-command
        (cond ((executable-find "gio") "gio trash --")
              ((executable-find "trash-put") "trash-put --"))
        (user-error "`delete-by-moving-to-trash' is set but neither gio nor trash-put was found; set `satchel-trash-command'"))))

(defun satchel--op-command (op)
  "Return the shell command for OP.
Moves within one filesystem use `mv' (a plain rename, instant at any
size).  Files on a different filesystem from the destination still use
rsync, which gives progress output and resumable transfers; that path
also prunes the empty directories rsync leaves behind."
  (pcase (satchel-op-type op)
    ('copy (satchel--rsync-cmd 'copy (satchel-op-files op) (satchel-op-dest op)))
    ('move
     (let* ((files (satchel-op-files op))
            (dest  (satchel-op-dest op))
            ;; Stat the destination once, not once per file.
            (dev   (file-attribute-device-number
                    (file-attributes (expand-file-name dest))))
            fast slow)
       (dolist (f files)
         (if (and dev (equal dev (file-attribute-device-number
                                  (file-attributes (expand-file-name f)))))
             (push f fast)
           (push f slow)))
       (mapconcat #'identity
                  (delq nil
                        (list (and fast (satchel--mv-cmd (nreverse fast) dest))
                              (and slow (satchel--rsync-cmd 'move (nreverse slow) dest))))
                  "\n")))
    ('delete
     (let ((q (shell-quote-argument (car (satchel-op-files op))))
           (trash (satchel--trash-command)))
       (if trash
           (format "if [ -e %s ] || [ -L %s ]; then %s %s; fi" q q trash q)
         (format "rm -rf -- %s" q))))))

;; ---------------------------------------------------------------------
;; Working with the queue (enqueue, drop, unmark sync)
;; ---------------------------------------------------------------------

(defun satchel--enqueue-op-no-save (type files dest)
  "Append a new operation of TYPE on FILES and return it.
The operation starts as `waiting'.  DEST is the destination directory
for `copy'/`move' (nil for `delete').  The caller must save the queue."
  (satchel--queue-writable)
  (let ((op (satchel-op-create
             :id satchel--next-id
             :type type
             :files (mapcar #'expand-file-name files)
             :dest (and dest (file-name-as-directory (expand-file-name dest)))
             :status 'waiting
             :error nil)))
    (cl-incf satchel--next-id)
    (setq satchel--script-ops (append satchel--script-ops (list op)))
    op))

(defun satchel--enqueue-op (type files &optional dest)
  "Append a new operation of TYPE (`copy', `move' or `delete') on FILES.
The operation is appended to the end of the queue and starts as
`waiting'; the queue is saved at once.  DEST is the destination
directory for `copy'/`move' (nil for `delete')."
  (let ((op (satchel--enqueue-op-no-save type files dest)))
    (satchel--queue-save)
    op))

(defun satchel--drop-files (files)
  "Forget FILES in `satchel-persistent-marks', the stash and the queue.
A copy/move operation loses just these files (and is dropped entirely
if that empties it); a delete operation is dropped outright.  One pass
over the stash and the queue, however many FILES there are.

Files referenced by a `running' operation are never dropped: they are
ignored, and their mark characters are painted back in Dired.  The
queue is saved if it changed.  Return the number of files dropped from
the queue, or nil if the queue did not change."
  (let* ((locked (satchel--running-files))
         (ignored (cl-remove-if-not (lambda (f) (gethash f locked)) files))
         (free (cl-remove-if (lambda (f) (gethash f locked)) files))
         (set (satchel--set free))
         (removed (make-hash-table :test 'equal))
         changed new-ops)
    ;; Remove the free files from the stored state *before* repainting
    ;; the ignored ones.  Repainting first would mark the free files
    ;; again (they are still in the table at that point), and the later
    ;; removal would leave those marks behind in Dired.
    (dolist (f free)
      (remhash f satchel-persistent-marks))
    ;; Clear the marks in every buffer, not just the one where the unmark
    ;; command ran: a parent buffer with an inserted subdirectory shows
    ;; the same file.
    (satchel--mark-in-all-buffers free ?\s)
    (setq satchel-stash
          (cl-remove-if (lambda (e) (gethash (car e) set)) satchel-stash))
    (dolist (op satchel--script-ops)
      (if (eq (satchel-op-status op) 'running)
          (push op new-ops)
        (let* ((old (satchel-op-files op))
               (kept (cl-remove-if (lambda (f) (gethash f set)) old)))
          (dolist (f old)
            (when (gethash f set)
              (puthash f t removed)))
          (unless (= (length kept) (length old))
            (setq changed t))
          (when kept
            (setf (satchel-op-files op) kept)
            (push op new-ops)))))
    (setq satchel--script-ops (nreverse new-ops))
    (when ignored
      ;; Put back only the marks we deliberately kept, never the free
      ;; files that were just unmarked.
      (let ((table (make-hash-table :test 'equal)))
        (dolist (f ignored)
          (when-let* ((char (gethash f satchel-persistent-marks)))
            (puthash f char table)))
        (satchel--paint-in-all-buffers table))
      (message "Ignoring %d unmarked file(s) of a running operation"
               (length ignored)))
    (when changed
      (satchel--queue-save))
    (and changed (hash-table-count removed))))

;; Keep the stash, the queue and the persistent marks in sync with the
;; built-in unmark commands.
;;
;; Instead of guessing which line an unmark command acted on (`DEL' acts
;; on the previous line, `u' with a numeric prefix on several lines,
;; `U'/`M-DEL' on all of them), look at the result: any tracked file whose
;; line now has a blank mark column was unmarked.
(defun satchel--unmarked-tracked-files ()
  "Tracked files listed in this buffer whose mark column is now blank."
  (let (result)
    (when (> (hash-table-count satchel-persistent-marks) 0)
      (satchel--map-listed
       satchel-persistent-marks
       (lambda (file _char bol)
         (when (eq (char-after bol) ?\s)
           (push file result)))))
    result))

(defun satchel--sync-after-unmark (&rest _)
  "Forget tracked files that are unmarked in the current Dired buffer.
Drops them from `satchel-persistent-marks', `satchel-stash' and the
queue.  Meant as :after advice on the Dired unmark commands."
  (when (and (derived-mode-p 'dired-mode)
             (> (hash-table-count satchel-persistent-marks) 0))
    (when-let* ((dropped (satchel--unmarked-tracked-files)))
      (when-let* ((removed (satchel--drop-files dropped)))
        (satchel--preview-refresh-if-open)
        (message "Removed queued operation(s) for %d unmarked file(s)"
                 removed)))))

(dolist (cmd '(dired-unmark
               dired-unmark-backward
               dired-unmark-all-marks
               dired-unmark-all-files))
  (advice-add cmd :after #'satchel--sync-after-unmark))

;; ---------------------------------------------------------------------
;; Pack / cut / unpack (stash)
;; ---------------------------------------------------------------------

(defun satchel--kind-char (kind)
  "Return the marker character for satchel entries of KIND."
  (if (eq kind 'cut) satchel-cut-marker-char satchel-copy-marker-char))

(defun satchel--stash-files (kind)
  "Return the files in the satchel that are packed as KIND."
  (cl-loop for (file . k) in satchel-stash
           when (eq k kind) collect file))

(defun satchel--release-marks (files)
  "Forget the stored mark characters of FILES and clear them."
  (dolist (f files)
    (satchel--forget-mark f))
  (satchel--mark-in-all-buffers files ?\s))

(defun satchel--release-unneeded-marks (files)
  "Clear the mark characters of FILES that are neither packed nor queued.
Used after removing an operation from the queue: a file that another
operation still references, or that has been packed again, keeps its
mark."
  (let ((queued (satchel--queued-file-set))
        (stashed (satchel--set (mapcar #'car satchel-stash))))
    (satchel--release-marks
     (cl-remove-if (lambda (f)
                     (or (gethash f queued) (gethash f stashed)))
                   files))))

(defun satchel--star-marked-files ()
  "Return the absolute names of files carrying the plain `*' mark.
Files already marked `y'/`x' (packed or queued) or `D' (flagged) are
not included, so packing never picks up the satchel's own marks."
  (let ((case-fold-search nil)
        files)
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward "^\\*" nil t)
        (when-let* ((f (dired-get-filename nil t)))
          (push f files))
        (forward-line 1)))
    (nreverse files)))

(defun satchel--check-not-queued (files)
  "Refuse FILES that a queued move or delete will take away."
  (when satchel--script-ops
    (let ((gone (make-hash-table :test 'equal)))
      (dolist (op satchel--script-ops)
        (when (memq (satchel-op-type op) '(move delete))
          (dolist (f (satchel-op-files op))
            (puthash f t gone))))
      (dolist (f files)
        (when (gethash f gone)
          (user-error "`%s' already has a queued move/delete; unmark it first (u)"
                      (file-name-nondirectory f)))))))

(defun satchel--check-eligible (files &optional dir)
  "Refuse FILES that are `.', `..' or have a queued move/delete.
When DIR (the directory of the Dired line the files came from) is
given, also refuse a name that resolves to DIR itself or to its parent,
in case `dired-get-filename' resolves the `.' and `..' lines that way."
  (let* ((cur (and dir (directory-file-name (expand-file-name dir))))
         (parent (and cur (directory-file-name (file-name-directory cur)))))
    (dolist (f files)
      (when (or (member (file-name-nondirectory f) '("." ".."))
                (and cur (member (directory-file-name f) (list cur parent))))
        (user-error "Cannot operate on `.' or `..'"))))
  (satchel--check-not-queued files))

(defun satchel--pack (kind)
  "Add the `*'-marked files (or the file at point) to the satchel as KIND.
The satchel accumulates across Dired buffers; a file that is already
in it just has its kind switched.  When acting on the file at point
\(no `*' marks), move to the next line afterwards, like `d' does."
  (unless (derived-mode-p 'dired-mode)
    (user-error "Run this from a Dired buffer"))
  (let* ((star-files (satchel--star-marked-files))
         (files (or star-files
                    (list (or (dired-get-filename nil t)
                              (user-error "No file at point")))))
         (char (satchel--kind-char kind))
         (index (make-hash-table :test 'equal))
         (added nil)
         (changed 0))
    (satchel--check-eligible files (dired-current-directory))
    (dolist (e satchel-stash) (puthash (car e) e index))
    (dolist (f files)
      (let ((entry (gethash f index)))
        (cond
         ((null entry)
          (cl-incf changed)
          (let ((new (cons f kind)))
            (puthash f new index)
            (push new added)))
         ((not (eq (cdr entry) kind))
          (cl-incf changed)
          (setcdr entry kind))))
      ;; Always redraw the mark: a `*' may have replaced an earlier one.
      (satchel--record-mark f char))
    (setq satchel-stash (nconc satchel-stash (nreverse added)))
    ;; Mark in every Dired buffer showing these files, not just this one,
    ;; so no buffer looks "unmarked" to `satchel--sync-after-unmark'.
    (satchel--mark-in-all-buffers files char)
    ;; Acting on the file at point: advance like `dired-flag-file-deletion'.
    (unless star-files
      (dired-next-line 1))
    (message "Packed %d file(s) to %s (satchel now has %d)"
             changed (if (eq kind 'cut) "move" "copy") (length satchel-stash))))

(defun satchel-pack ()
  "Pack the marked files (or the file at point) to be COPIED.
Bound to `y'.  See `satchel--pack'."
  (interactive)
  (satchel--pack 'copy))

(defun satchel-cut ()
  "Pack the marked files (or the file at point) to be MOVED.
Bound to `x'.  See `satchel--pack'."
  (interactive)
  (satchel--pack 'cut))

(defun satchel-unpack ()
  "Empty the satchel and clear its stored mark characters.
Files that still have a queued operation keep their mark (it is the
\"queued\" indicator).  Use `dired-unmark' on a queued file, or
`satchel-script-clear' to drop everything queued."
  (interactive)
  ;; Keep the marks of everything that is still waiting for the executor.
  (let ((pending (satchel--queued-file-set)))
    (satchel--release-marks
     (cl-remove-if (lambda (f) (gethash f pending))
                   (mapcar #'car satchel-stash))))
  (setq satchel-stash nil)
  ;; A file packed again after it was pasted loses its packed mark here,
  ;; but it still has queued work, so redraw it with the queued mark.
  (satchel--paint-in-all-buffers satchel-persistent-marks)
  (message "Satchel emptied"))

;; ---------------------------------------------------------------------
;; Command building (used when an operation starts)
;; ---------------------------------------------------------------------

(defun satchel--dest-nonposix-p (dir)
  "Return non-nil if DIR lives on a FAT/exFAT/NTFS-like filesystem.
Asks GNU `stat'.  Anything that goes wrong (BSD stat, missing
directory, remote path) counts as \"no\"."
  (and (not (file-remote-p dir))
       (executable-find "stat")
       (let ((type (ignore-errors
                     (car (process-lines "stat" "-f" "-c" "%T"
                                         (expand-file-name dir))))))
         (and type (member type satchel-nonposix-fs-types) t))))

(defun satchel--rsync-cmd (mode files dest-dir)
  "Build the shell command string for copying or moving FILES into DEST-DIR.
MODE is either `copy' or `move'.  `--partial' lets interrupted large
files resume when the operation is retried.

For `move', rsync's `--remove-source-files' deletes only files, never
directories, so a second line prunes the empty directory tree left
behind in the source.  `find -empty -delete' removes only directories
that are really empty, and `|| true' keeps a missing source (e.g. on a
re-run of a partially completed operation) from aborting the script
under `set -e'."
  (let* ((dest (file-name-as-directory (expand-file-name dest-dir)))
         (base (if (satchel--dest-nonposix-p dest)
                   satchel-rsync-flags-nonposix
                 satchel-rsync-flags))
         (flags (if (eq mode 'move)
                    (concat base " --remove-source-files --ignore-missing-args")
                  base))
         (sources (mapconcat (lambda (f) (shell-quote-argument (expand-file-name f)))
                             files " "))
         (rsync (format "rsync %s -- %s %s" flags sources (shell-quote-argument dest))))
    (if (eq mode 'move)
        (concat rsync "\n"
                (format "find %s -depth -type d -empty -delete || true" sources))
      rsync)))

(defun satchel--mv-cmd (files dest-dir)
  "Build idempotent `mv' commands, one line per file in FILES.
DEST-DIR is the destination directory.  Each line skips sources that no
longer exist, so retrying a partially completed operation is safe under
`set -e'."
  (let ((dest (shell-quote-argument
               (file-name-as-directory (expand-file-name dest-dir)))))
    (mapconcat
     (lambda (f)
       (let ((q (shell-quote-argument (expand-file-name f))))
         (format "if [ -e %s ] || [ -L %s ]; then mv -- %s %s; fi"
                 q q q dest)))
     files "\n")))

;; ---------------------------------------------------------------------
;; Executor
;; ---------------------------------------------------------------------

(defun satchel--op-script (op)
  "Return the complete bash program for OP."
  (concat "set -xeuo pipefail\n\n"
          (satchel--op-command op)
          "\n"))

(defun satchel--executor-write-script (program)
  "Write PROGRAM to a fresh temporary file and return that file.
The file is run by bash and deleted when the operation's process ends."
  (let ((file (make-temp-file "dired-satchel-op-" nil ".sh")))
    (condition-case err
        (progn
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file file
              (insert program)))
          file)
      (error
       (ignore-errors (delete-file file))
       (signal (car err) (cdr err))))))

(defun satchel--executor-note-round ()
  "Separate a new round from earlier output in the execution buffer.
Old output is kept so the details of a failed round remain available."
  (let ((buf (get-buffer-create satchel--execute-buffer)))
    (with-current-buffer buf
      (when (> (buffer-size) 0)
        (let ((inhibit-read-only t))
          (goto-char (point-max))
          (insert (format "\n=== satchel round %s ===\n"
                          (format-time-string "%Y-%m-%d %H:%M:%S"))))))))

(defun satchel--executor-note (text)
  "Append TEXT to the execution buffer."
  (with-current-buffer (get-buffer-create satchel--execute-buffer)
    (let ((inhibit-read-only t))
      (goto-char (point-max))
      (insert text))))

(defconst satchel--rsync-progress-regexp
  (concat "\\`[[:space:]]*"
          "\\([^[:space:]]+\\)[[:space:]]+"
          "\\([0-9]+\\)%[[:space:]]+"
          "\\([^[:space:]]+\\)[[:space:]]+"
          "\\([0-9-]+:[0-9-][0-9-]:[0-9-][0-9-]\\)")
  "Regexp matching one rsync `--info=progress2' line.
The groups are the transferred amount, percent, rate and ETA.")

(defconst satchel--progress-refresh-interval 0.5
  "Minimum seconds between preview refreshes caused by progress output.")

(defvar satchel--last-progress-refresh nil
  "Time of the last progress-driven preview refresh, or nil.")

(defun satchel--executor-progress-line (line)
  "Return a progress plist parsed from LINE, or nil.
LINE is one CR/LF-delimited piece of rsync output.  Parsing failures
return nil: progress display must never affect the real output."
  (ignore-errors
    (when (string-match satchel--rsync-progress-regexp line)
      (list :transferred (match-string 1 line)
            :percent (string-to-number (match-string 2 line))
            :rate (match-string 3 line)
            :eta (match-string 4 line)))))

(defun satchel--progress-maybe-refresh ()
  "Refresh the queue preview if it is visible and the interval passed.
A hidden preview keeps its parsed progress in the op, and is redrawn
when it is next shown (or by the sentinel when the operation ends)."
  (when (and (get-buffer-window satchel--preview-buffer 'visible)
             (or (null satchel--last-progress-refresh)
                 (>= (float-time (time-since satchel--last-progress-refresh))
                     satchel--progress-refresh-interval)))
    (setq satchel--last-progress-refresh (current-time))
    (satchel--preview-refresh-if-open)))

(defun satchel--executor-update-progress (proc chunk)
  "Parse CHUNK for rsync progress and update the op running on PROC.
Only processes whose generated command used `--info=progress2' are
parsed: per-file `--progress' percentages must not be shown as overall
progress.  The process property `satchel-progress-tail' carries an
incomplete line across filter calls.  Do nothing once the sentinel
marked PROC finished, or if its operation is no longer running."
  (when (process-get proc 'satchel-progress2)
    (let* ((op (process-get proc 'satchel-op))
           (finished (process-get proc 'satchel-finished))
           (old-tail (or (process-get proc 'satchel-progress-tail) ""))
           (text (concat old-tail chunk))
           (parts (split-string text "[\r\n]" nil))
           (tail (car (last parts)))
           progress)
      (process-put proc 'satchel-progress-tail
                   (if (> (length tail) 4096)
                       (substring tail (- (length tail) 4096))
                     tail))
      (when (and op
                 (not finished)
                 (eq (satchel-op-status op) 'running))
        (dolist (part (butlast parts))
          (when-let* ((parsed (satchel--executor-progress-line part)))
            (setq progress parsed)))
        (when progress
          (setf (satchel-op-progress op) progress)
          (satchel--progress-maybe-refresh))))))

(defun satchel--executor-install-filter (proc)
  "Wrap PROC's original output filter with progress parsing.
Called immediately after `make-process', before Emacs can process any
output from PROC.  The original filter still inserts the output, so
buffer contents, CR handling and scrolling stay exactly as before."
  (when-let* ((default-filter (process-filter proc)))
    (set-process-filter
     proc
     (lambda (process chunk)
       (funcall default-filter process chunk)
       (ignore-errors (satchel--executor-update-progress process chunk))))))

(defun satchel--executor-precheck (op)
  "Return a failure reason string for OP, or nil if it may start.
The destination of a copy/move must still be a directory, sources must
still exist, and the destination must pass the same checks as paste.
The script's own guards are for idempotency only; they must not turn a
real failure into a success.

Only for an operation that has already been attempted: a `move' source
that is gone but whose target exists in the destination is treated as
already moved, so a retry can finish the remaining files.  A missing
source with no target is still an error, and a first attempt always
requires every source, so a source deleted by the user is reported.

Directory-onto-directory conflicts stay rejected as at paste time for
a first attempt and for same-filesystem moves, where `mv' does not merge
directories the way rsync does.  A retried cross-filesystem directory
move is allowed to find its partial copy in the destination, since
rsync merges it.  Type conflicts are checked as at paste time."
  (pcase (satchel-op-type op)
    ((or 'copy 'move)
     (let* ((type (satchel-op-type op))
            (attempted (satchel-op-attempted op))
            (files (satchel-op-files op))
            (dest (satchel-op-dest op))
            (moved (and attempted (eq type 'move)
                        (cl-remove-if-not
                         (lambda (f)
                           (and (not (file-exists-p f))
                                (not (file-symlink-p f))
                                (let ((target (expand-file-name
                                               (satchel--base-name f) dest)))
                                  (or (file-exists-p target)
                                      (file-symlink-p target)))))
                         files)))
            (remaining (cl-remove-if (lambda (f) (member f moved)) files))
            ;; A resumed rsync move of a directory legitimately finds the
            ;; partial copy in the destination; rsync merges it.  Same
            ;; device moves use `mv', which cannot merge, so they stay
            ;; rejected.
            (resumable
             (and attempted (eq type 'move)
                  (let ((dest-dev (file-attribute-device-number
                                   (file-attributes (expand-file-name dest)))))
                    (cl-remove-if-not
                     (lambda (f)
                       (and (satchel--real-directory-p f)
                            (not (and dest-dev
                                      (equal dest-dev
                                             (file-attribute-device-number
                                              (file-attributes
                                               (expand-file-name f))))))))
                     remaining))))
            (missing (cl-remove-if
                      (lambda (f) (or (file-exists-p f) (file-symlink-p f)))
                      remaining)))
       (cond
        ((not (file-directory-p dest))
         (format "destination missing: %s" (abbreviate-file-name dest)))
        (missing
         (format "source missing: %s"
                 (string-join (mapcar #'abbreviate-file-name missing) ", ")))
        (t
         (condition-case err
             (if (eq type 'copy)
                 (satchel--check-paste files nil dest)
               (satchel--check-paste
                nil
                (cl-remove-if (lambda (f) (member f resumable)) remaining)
                dest))
           (user-error (error-message-string err)))))))
    ('delete nil)))

(defun satchel--fail-op (op reason)
  "Mark OP as `failed' with REASON, save, and record the round failure.
A save error is reported but does not abort the executor: the round
still has to finish and release its lock."
  (setf (satchel-op-status op) 'failed
        (satchel-op-error op) reason)
  (setq satchel--round-failure (cons op reason))
  (condition-case err
      (satchel--queue-save)
    (error
     (message "Satchel: could not save the queue: %s"
              (error-message-string err))))
  (satchel--preview-refresh-if-open)
  (message "Satchel operation #%d failed: %s" (satchel-op-id op) reason))

(defun satchel--executor-save-after-op (op action)
  "Save the queue after OP's ACTION.
ACTION is a past-tense phrase describing what happened to OP.  On a
save error, record a message in `satchel--round-save-error' so the
round can stop without claiming that the operation itself failed.
Return non-nil if the save succeeded."
  (condition-case err
      (progn
        (satchel--queue-save)
        t)
    (error
     (setq satchel--round-save-error
           (format "operation #%d %s, but the queue could not be saved: %s; it may run again after a restart"
                   (satchel-op-id op) action (error-message-string err)))
     (satchel--preview-refresh-if-open)
     (message "Satchel: %s" satchel--round-save-error)
     nil)))

(defun satchel--start-op (op)
  "Start OP's process.  Return non-nil if a process was started.
A failed pre-check, script write, queue save or process creation marks
OP as `failed' (and lets the round finish) instead of signalling."
  (catch 'satchel-start-failed
    (let ((failure (satchel--executor-precheck op)))
      (when failure
        (satchel--fail-op op failure)
        (throw 'satchel-start-failed nil)))
    (let* ((program (satchel--op-script op))
           (progress2-p (and (string-match-p "--info=progress2" program) t))
           (script (condition-case err
                       (satchel--executor-write-script program)
                     (error
                      (satchel--fail-op
                       op (format "could not write the operation program: %s"
                                  (error-message-string err)))
                      nil)))
           ;; Remember the previous value so a failure before the
           ;; process is created can put it back.
           (was-attempted (satchel-op-attempted op)))
      (unless script
        (throw 'satchel-start-failed nil))
      (setf (satchel-op-progress op) nil)
      (setq satchel--last-progress-refresh nil)
      (setf (satchel-op-status op) 'running
            (satchel-op-error op) nil
            (satchel-op-attempted op) t)
      (condition-case err
          (satchel--queue-save)
        (error
         (setf (satchel-op-status op) 'waiting
               (satchel-op-error op) nil
               (satchel-op-attempted op) was-attempted)
         (ignore-errors (delete-file script))
         (let ((reason (format "could not save the queue: %s"
                               (error-message-string err))))
           (setq satchel--round-failure (cons op reason))
           (message "Satchel: %s; stopping the executor" reason))
         (throw 'satchel-start-failed nil)))
      (satchel--preview-refresh-if-open)
      (satchel--executor-note
       (format "\n=== op #%d: %s ===\n"
               (satchel-op-id op) (satchel--op-comment op)))
      (condition-case err
          (let ((default-directory
                  (file-name-directory (satchel--queue-file))))
            (let ((proc (make-process
                         :name "satchel-op"
                         :buffer (get-buffer-create satchel--execute-buffer)
                         :command (list (or (executable-find "bash") "bash")
                                        script)
                         :coding 'utf-8-unix
                         :noquery t
                         :sentinel (lambda (process event)
                                     (ignore-errors (delete-file script))
                                     (satchel--sentinel process event)))))
              ;; The sentinel identifies its operation from the process
              ;; itself, so a late sentinel can never touch a newer op.
              (process-put proc 'satchel-op op)
              (process-put proc 'satchel-progress2 progress2-p)
              (satchel--executor-install-filter proc)
              t))
        (error
         (ignore-errors (delete-file script))
         ;; The process never started, so undo the attempted mark that
         ;; was saved together with the running state.
         (setf (satchel-op-attempted op) was-attempted)
         (satchel--fail-op
          op (format "could not start process: %s"
                     (error-message-string err)))
         nil)))))

(defun satchel--sentinel (proc _event)
  "Handle the end of an operation process PROC.
Exit status zero removes the operation and continues; anything else
marks it failed and stops the executor.  A kill requested with
`satchel-script-kill' leaves the operation `pending' instead.

All per-operation state is taken from PROC, not from globals, so a
sentinel that runs after a newer operation started still finishes the
right operation.  The round is finished even if cleanup or saving
signals, so the executor lock cannot be stranded."
  (when (memq (process-status proc) '(exit signal))
    (let ((op (process-get proc 'satchel-op))
          (killed (process-get proc 'satchel-killed))
          (proc-status (process-status proc))
          (code (process-exit-status proc)))
      ;; A late filter must not resurrect progress after this point.
      (process-put proc 'satchel-finished t)
      (process-put proc 'satchel-progress-tail nil)
      (when op
        (setf (satchel-op-progress op) nil))
      (setq satchel--last-progress-refresh nil)
      (unwind-protect
          (condition-case err
              (when op
                (cond
                 (killed
                  ;; `satchel--start-op' saved attempted together with
                  ;; running before creating the process.
                  (setq satchel--round-killed t)
                  (setf (satchel-op-status op) 'pending
                        (satchel-op-error op) nil)
                  (satchel--executor-save-after-op
                   op "was killed and is pending again")
                  (satchel--preview-refresh-if-open)
                  (message "Killed operation #%d; it is pending again"
                           (satchel-op-id op)))
                 ((and (eq proc-status 'exit) (zerop code))
                  (setq satchel--script-ops
                        (delq op satchel--script-ops))
                  (satchel--release-unneeded-marks (satchel-op-files op))
                  (cl-incf satchel--round-successes)
                  (satchel--executor-save-after-op op "succeeded")
                  (satchel--preview-refresh-if-open)
                  (message "Satchel operation #%d finished (%d left in the queue)"
                           (satchel-op-id op) (length satchel--script-ops)))
                 (t
                  (satchel--fail-op
                   op (format "%s with status %s"
                              (if (eq proc-status 'signal)
                                  "killed" "exited")
                              code)))))
            (error
             (message "Satchel: error while finishing operation #%s: %s"
                      (if op (satchel-op-id op) "?")
                      (error-message-string err))
             (when op
               (setq satchel--round-failure
                     (cons op (error-message-string err)))
               (satchel--preview-refresh-if-open))))
        (satchel--run-next)))))

(defun satchel--executor-finish (reason)
  "Finish the current round for REASON, releasing the lock and notifying.
REASON is one of `done', `stopped', `killed', `failed' or `save-error'."
  (when satchel--script-start-time
    (let* ((duration (float-time (time-since satchel--script-start-time)))
           (done satchel--round-successes)
           (failure satchel--round-failure)
           (save-error satchel--round-save-error)
           (success (and (not save-error)
                         (memq reason '(done stopped killed))))
           (detail
            (if save-error
                save-error
              (pcase reason
                ('done
                 (format "queue finished, %d operation(s) completed" done))
                ('stopped
                 (format "stopped by user after %d operation(s)" done))
                ('killed
                 (format "operation killed; it is pending again (%d completed)"
                         done))
                ('failed
                 (format "stopped: operation #%d failed: %s"
                         (satchel-op-id (car failure)) (cdr failure)))
                (_ (format "stopped (%s)" reason))))))
      (setq satchel--script-start-time nil
            satchel--round-successes 0
            satchel--round-failure nil
            satchel--round-killed nil
            satchel--round-save-error nil
            satchel--executor-stop-requested nil)
      (satchel--lock-release)
      (satchel--notify success detail duration (and save-error t))
      (message "Satchel %s (%s)"
               detail (satchel--format-duration duration)))))

(defun satchel--executor-ensure-running ()
  "Start the executor if it is idle and a `pending' operation exists.
Takes the single-instance lock before the first process starts."
  (unless (satchel--script-running-p)
    (unless satchel--script-start-time
      (unless (satchel--first-pending-op)
        (user-error "No pending satchel operations"))
      (satchel--lock-acquire)
      (setq satchel--script-start-time (current-time)
            satchel--round-successes 0
            satchel--round-failure nil
            satchel--round-killed nil
            satchel--round-save-error nil
            satchel--executor-stop-requested nil)
      (satchel--executor-note-round))
    (satchel--run-next)))

(defun satchel--run-next ()
  "Run the first `pending' operation, or finish the round.
Stopping, killing and failures end the round without starting another
operation.  Success is handled by the process sentinel, which calls this
again for the next operation."
  (cond
   ((satchel--script-running-p) nil)
   (satchel--round-save-error (satchel--executor-finish 'save-error))
   (satchel--round-failure (satchel--executor-finish 'failed))
   (satchel--round-killed (satchel--executor-finish 'killed))
   (satchel--executor-stop-requested (satchel--executor-finish 'stopped))
   (t
    (let ((op (satchel--first-pending-op)))
      (if (null op)
          (satchel--executor-finish 'done)
        (condition-case err
            (unless (satchel--start-op op)
              (satchel--executor-finish 'failed))
          (error
           (message "Satchel: could not start operation #%d: %s"
                    (satchel-op-id op) (error-message-string err))
           (setq satchel--round-failure
                 (cons op (error-message-string err)))
           (satchel--executor-finish 'failed))))))))

(defun satchel--format-duration (seconds)
  "Format SECONDS as e.g. \"2m 14s\" or \"37s\"."
  (let ((secs (round seconds)))
    (if (>= secs 60)
        (format "%dm %ds" (/ secs 60) (% secs 60))
      (format "%ds" secs))))

(defun satchel--notify (success detail duration &optional warning)
  "Notify that the satchel round has finished.
SUCCESS is non-nil if the round ended cleanly; DETAIL is a one-line
description; DURATION is the round's wall-clock length in seconds.
WARNING non-nil means the round ended with a problem that is not an
operation failure (for example the queue could not be saved): the
notification is critical, but does not claim that an operation failed.

Rounds of at least `satchel-notify-persistent-threshold' seconds get a
persistent notification (`:timeout 0' per the Desktop Notifications
spec; most daemons honor this as \"never expire\").  Shorter runs get
an auto-expiring one (`satchel-notify-short-timeout').  Never signals:
a missing notification daemon must not break the finish handler."
  (when (and satchel-notify-on-finish
             (fboundp 'notifications-notify))
    (condition-case err
        (let* ((title "Dired Satchel")
               (persistent (>= duration satchel-notify-persistent-threshold))
               (body (cond
                      (success
                       (format "Satchel %s (%s)"
                               detail (satchel--format-duration duration)))
                      (warning
                       (format "Satchel: %s (%s)"
                               (truncate-string-to-width detail 180 nil nil "...")
                               (satchel--format-duration duration)))
                      (t
                       (format "Satchel FAILED after %s: %s"
                               (satchel--format-duration duration)
                               (truncate-string-to-width detail 180 nil nil "..."))))))
          (notifications-notify :title title :body body
                                :urgency (if success 'normal 'critical)
                                :timeout (if persistent
                                             0
                                           satchel-notify-short-timeout)))
      (error (message "dired-satchel: notification failed: %s"
                      (error-message-string err))))))

;; ---------------------------------------------------------------------
;; Preview buffer
;; ---------------------------------------------------------------------

(defun satchel--preview-action (op)
  "Return OP's action word, propertized for the preview."
  (pcase (satchel-op-type op)
    ('copy   (propertize "copy"   'face 'success))
    ('move   (propertize "move"   'face 'warning))
    ('delete (propertize "delete" 'face 'error))))

(defun satchel--preview-progress-text (op)
  "Return a short progress string for OP, or nil if it has none."
  (when-let* ((progress (satchel-op-progress op))
              (percent (plist-get progress :percent)))
    (let ((rate (plist-get progress :rate)))
      (if (and rate
               (not (string-empty-p rate))
               (not (string= rate "--")))
          (format "%d%% %s" percent rate)
        (format "%d%%" percent)))))

(defun satchel--preview-status-label (op)
  "Return OP's status, propertized for the preview.
A running operation also shows its rsync percent and rate when known."
  (pcase (satchel-op-status op)
    ('running
     (let ((progress (satchel--preview-progress-text op)))
       (propertize (if progress (concat "running " progress) "running")
                   'face '(:inherit success :weight bold))))
    ('pending (propertize "pending" 'face 'warning))
    ('waiting (propertize "waiting" 'face 'shadow))
    ('failed  (propertize "failed"  'face 'error))
    (other    (propertize (format "%s" other) 'face 'shadow))))

(defun satchel--preview-file-names (op)
  "Return a short one-line summary of OP's files."
  (let* ((files (satchel-op-files op))
         (n (length files))
         (names (mapcar (lambda (f)
                          (file-name-nondirectory (directory-file-name f)))
                        files)))
    (if (= n 1)
        (car names)
      (format "%d files: %s%s"
              n
              (string-join (seq-take names 3) ", ")
              (if (> n 3) (format ", +%d" (- n 3)) "")))))

(defun satchel--preview-target (op)
  "Return a short description of where OP works, for the preview."
  (pcase (satchel-op-type op)
    ((or 'copy 'move)
     (concat (propertize "→ " 'face 'shadow)
             (abbreviate-file-name (satchel-op-dest op))))
    ('delete
     (concat (propertize "from " 'face 'shadow)
             (abbreviate-file-name
              (file-name-directory
               (directory-file-name (car (satchel-op-files op)))))))))

(defun satchel--preview-error-suffix (op)
  "Return a short error suffix for failed OP, or nil."
  (when (eq (satchel-op-status op) 'failed)
    (concat " "
            (propertize
             (format "[%s]"
                     (truncate-string-to-width
                      (satchel--sanitize-comment
                       (or (satchel-op-error op) "failed"))
                      50 nil nil "..."))
             'face 'error))))

(defun satchel--preview-entries ()
  "Return `tabulated-list-entries' for the satchel queue."
  (cl-loop for op in satchel--script-ops
           for index from 1
           collect (list op
                         (vector (propertize (number-to-string index) 'face 'shadow)
                                 (satchel--preview-status-label op)
                                 (satchel--preview-action op)
                                 (satchel--preview-file-names op)
                                 (concat (satchel--preview-target op)
                                         (satchel--preview-error-suffix op))))))

(defun satchel--preview-update-summary ()
  "Update the mode-line summary of the queue preview."
  (setq mode-line-process (format " [%s]" (satchel--queue-summary))))

(defvar-local satchel--preview-expanded nil
  "Map of expanded operation ids to (SIGNATURE . COMMAND).
Buffer-local to the queue preview; the command is a snapshot taken when
the operation was expanded.")

(defun satchel--preview-command (op)
  "Return OP's generated command, or a fallback string."
  (condition-case err
      (satchel--op-command op)
    (error
     (format "<could not generate the command: %s>"
             (error-message-string err)))))

(defun satchel--preview-command-signature (op)
  "Return the command-relevant fields of OP."
  (list (satchel-op-type op) (satchel-op-files op) (satchel-op-dest op)))

(defun satchel--preview-detail-string (op command)
  "Return the inline detail text for OP and its COMMAND snapshot."
  (let* ((files (satchel-op-files op))
         (max-files 8)
         (lines (list (propertize "  Files" 'face 'bold))))
    (dolist (f (seq-take files max-files))
      (push (concat "    " (propertize f 'face 'dired-filename)) lines))
    (when (> (length files) max-files)
      (push (format "    %s"
                    (propertize (format "+%d more" (- (length files) max-files))
                                'face 'shadow))
            lines))
    (when-let* ((dest (satchel-op-dest op)))
      (push (propertize "  Destination" 'face 'bold) lines)
      (push (format "    %s" (abbreviate-file-name dest)) lines))
    (push (propertize "  Status" 'face 'bold) lines)
    (push (format "    %s" (symbol-name (satchel-op-status op))) lines)
    (when-let* ((progress (satchel-op-progress op)))
      (push (propertize "  Progress" 'face 'bold) lines)
      (let ((text (format "    %d%% at %s, ETA %s"
                          (plist-get progress :percent)
                          (or (plist-get progress :rate) "?")
                          (or (plist-get progress :eta) "?"))))
        (when-let* ((transferred (plist-get progress :transferred)))
          (setq text (concat text (format " (transferred %s)" transferred))))
        (push text lines)))
    (when-let* ((error (satchel-op-error op)))
      (push (propertize "  Error" 'face 'bold) lines)
      (dolist (line (split-string error "\n"))
        (push (format "    %s" line) lines)))
    (push (propertize "  Command" 'face 'bold) lines)
    (dolist (line (split-string command "\n"))
      (push (format "    %s" line) lines))
    ;; Start with a newline but do not end with one: the row's own
    ;; newline terminates the last detail line.
    (concat "\n" (mapconcat #'identity (nreverse lines) "\n"))))

(defun satchel--preview-apply-details ()
  "Rebuild expanded-detail overlays after reprinting the preview."
  (unless (hash-table-p satchel--preview-expanded)
    (setq-local satchel--preview-expanded (make-hash-table :test 'equal)))
  (let ((alive (satchel--set (mapcar #'satchel-op-id satchel--script-ops)))
        stale
        (positions (make-hash-table :test 'equal)))
    (maphash (lambda (id _)
               (unless (gethash id alive)
                 (push id stale)))
             satchel--preview-expanded)
    (dolist (id stale)
      (remhash id satchel--preview-expanded))
    (when (> (hash-table-count satchel--preview-expanded) 0)
      (save-excursion
        (goto-char (point-min))
        (unless tabulated-list-use-header-line
          (forward-line 1))
        (while (not (eobp))
          (let ((op (tabulated-list-get-id)))
            (when (satchel-op-p op)
              (puthash (satchel-op-id op)
                       (cons (line-beginning-position) (line-end-position))
                       positions)))
          (forward-line 1)))
      (dolist (op satchel--script-ops)
        (let* ((id (satchel-op-id op))
               (entry (gethash id satchel--preview-expanded)))
          (when entry
            (let ((signature (satchel--preview-command-signature op)))
              (unless (equal signature (car entry))
                (setcar entry signature)
                (setcdr entry (satchel--preview-command op))))
            (when-let* ((bounds (gethash id positions)))
              (let ((ov (make-overlay (car bounds) (cdr bounds))))
                (overlay-put ov 'satchel-detail t)
                (overlay-put ov 'satchel-detail-id id)
                (overlay-put ov 'evaporate t)
                (overlay-put ov 'after-string
                             (satchel--preview-detail-string
                              op (cdr entry)))))))))))

(defun satchel-preview-toggle-detail ()
  "Expand or collapse the operation at point inline."
  (interactive)
  (unless (hash-table-p satchel--preview-expanded)
    (setq-local satchel--preview-expanded (make-hash-table :test 'equal)))
  (let* ((op (satchel--preview-current-op))
         (id (satchel-op-id op))
         (table satchel--preview-expanded))
    (if (gethash id table)
        (remhash id table)
      (puthash id
               (cons (satchel--preview-command-signature op)
                     (satchel--preview-command op))
               table))
    (satchel--preview-refresh)))

(defun satchel-preview-copy-command ()
  "Copy the current operation's command to the kill ring."
  (interactive)
  (let ((op (satchel--preview-current-op)))
    (kill-new (satchel--preview-command op))
    (message "Copied command for operation #%d" (satchel-op-id op))))

(defun satchel--preview-refresh ()
  "Reprint the queue preview from `satchel--script-ops'."
  (satchel--preview-update-summary)
  (tabulated-list-print t)
  (when (null satchel--script-ops)
    (let ((inhibit-read-only t))
      (goto-char (point-max))
      (insert "\n  " (propertize "No queued operations." 'face 'shadow) "\n")))
  (satchel--preview-apply-details)
  ;; `tabulated-list-print' also deletes the hl-line overlay; recreate it
  ;; for the selected preview window.
  (when (and hl-line-mode
             (eq (window-buffer (selected-window)) (current-buffer)))
    (hl-line-highlight))
  (force-mode-line-update))

(defun satchel--preview-revert (&rest _)
  "`revert-buffer-function' for the interactive queue preview."
  (satchel--preview-refresh))

(define-derived-mode satchel-preview-mode tabulated-list-mode "Satchel-Preview"
  "Major mode for reviewing and editing the satchel queue.

The queue is executed in order, so the order shown here is the order the
executor uses.  New operations enter as `waiting'; `x' releases them.
`TAB' or `RET' expands the operation at point inline.

\\{satchel-preview-mode-map}"
  (setq-local satchel--preview-expanded (make-hash-table :test 'equal))
  (setq tabulated-list-format
        [("#" 4 nil :right-align t)
         ("Status" 26 nil)
         ("Action" 7 nil)
         ("Files" 32 nil)
         ("Destination" 0 nil)])
  (setq tabulated-list-entries #'satchel--preview-entries)
  (setq tabulated-list-padding 1)
  (setq-local revert-buffer-function #'satchel--preview-revert)
  (hl-line-mode 1)
  (tabulated-list-init-header))

(define-key satchel-preview-mode-map (kbd "RET") #'satchel-preview-toggle-detail)
(define-key satchel-preview-mode-map (kbd "TAB") #'satchel-preview-toggle-detail)
(define-key satchel-preview-mode-map (kbd "j") #'next-line)
(define-key satchel-preview-mode-map (kbd "k") #'previous-line)
(define-key satchel-preview-mode-map (kbd "J") #'satchel-preview-move-op-down)
(define-key satchel-preview-mode-map (kbd "K") #'satchel-preview-move-op-up)
(define-key satchel-preview-mode-map (kbd "d") #'satchel-preview-delete-op)
(define-key satchel-preview-mode-map (kbd "R") #'satchel-preview-retarget-op)
(define-key satchel-preview-mode-map (kbd "M-<up>") #'satchel-preview-move-op-up)
(define-key satchel-preview-mode-map (kbd "C-<up>") #'satchel-preview-move-op-up)
(define-key satchel-preview-mode-map (kbd "M-<down>") #'satchel-preview-move-op-down)
(define-key satchel-preview-mode-map (kbd "C-<down>") #'satchel-preview-move-op-down)
(define-key satchel-preview-mode-map (kbd "x") #'satchel-preview-execute)
(define-key satchel-preview-mode-map (kbd "h") #'satchel-preview-toggle-status)
(define-key satchel-preview-mode-map (kbd "r") #'satchel-preview-retry-op)
(define-key satchel-preview-mode-map (kbd "S") #'satchel-script-stop)
(define-key satchel-preview-mode-map (kbd "C-c C-k") #'satchel-script-kill)
(define-key satchel-preview-mode-map (kbd "C-c C-y") #'satchel-preview-copy-command)
(define-key satchel-preview-mode-map (kbd "C") #'satchel-script-clear)
(define-key satchel-preview-mode-map (kbd "?") #'ignore)

;; Evil's state keymaps are consulted before a mode's local map, so
;; without this `K' would run `evil-lookup', `RET' would run `evil-ret'
;; and `TAB' would jump.  Elevating the map lets its own keys win; keys
;; it does not bind still fall through to Evil.
(with-eval-after-load 'evil
  (when (fboundp 'evil-make-overriding-map)
    (evil-make-overriding-map satchel-preview-mode-map)))

(defun satchel--preview-current-op ()
  "Return the queued operation at point in the preview."
  (or (tabulated-list-get-id)
      (user-error "No satchel operation at point")))

(defun satchel--preview-goto-index (index)
  "Move to the INDEXth (0-based) operation in the preview."
  (goto-char (point-min))
  (unless tabulated-list-use-header-line
    (forward-line 1))
  (forward-line (max 0 index))
  (beginning-of-line))

(defun satchel-preview-open ()
  "Open (or refresh) the interactive satchel queue preview."
  (interactive)
  (satchel--queue-ensure-loaded)
  (let ((buf (get-buffer-create satchel--preview-buffer)))
    (with-current-buffer buf
      (unless (derived-mode-p 'satchel-preview-mode)
        (satchel-preview-mode))
      (satchel--preview-refresh))
    (pop-to-buffer buf)))

(defun satchel--preview-refresh-if-open ()
  "Refresh the queue preview buffer if it is currently live."
  (when-let* ((buf (get-buffer satchel--preview-buffer)))
    (with-current-buffer buf
      (when (derived-mode-p 'satchel-preview-mode)
        (satchel--preview-refresh)))))

(defun satchel-preview-execute ()
  "Release and execute queued operations.
With a prefix argument, release only the operation at point."
  (interactive)
  (satchel--execute-queue
   (and current-prefix-arg (satchel--preview-current-op))))

(defun satchel--check-not-running (op action)
  "Signal a `user-error' if OP is running.
ACTION is the past participle used in the message, e.g. \"removed\"."
  (when (eq (satchel-op-status op) 'running)
    (user-error "Operation #%d is running and cannot be %s"
                (satchel-op-id op) action)))

(defun satchel-preview-delete-op ()
  "Remove the queued operation at point.
Only the operation is removed; files are not touched.  A file that no
operation references any more, and that is not packed in the satchel,
loses its mark.  The running operation cannot be removed."
  (interactive)
  (satchel--queue-writable)
  (let* ((op (satchel--preview-current-op))
         (files (satchel-op-files op))
         (type (satchel-op-type op))
         (index (cl-position op satchel--script-ops :test #'eq)))
    (satchel--check-not-running op "removed")
    (setq satchel--script-ops (delq op satchel--script-ops))
    (satchel--release-unneeded-marks files)
    (satchel--queue-save)
    (satchel--preview-refresh)
    (when satchel--script-ops
      (satchel--preview-goto-index
       (min index (1- (length satchel--script-ops)))))
    (message "Removed %s operation on %d file(s) (files untouched)"
             type (length files))))

(defun satchel--preview-move-op (delta)
  "Move the operation at point DELTA positions in the queue.
The running operation has a fixed position and cannot be swapped with."
  (satchel--queue-writable)
  (let* ((op (satchel--preview-current-op))
         (index (cl-position op satchel--script-ops :test #'eq))
         (target (+ index delta)))
    (satchel--check-not-running op "moved")
    (unless (and (>= target 0) (< target (length satchel--script-ops)))
      (user-error "Operation is already at the %s"
                  (if (< delta 0) "top" "bottom")))
    (let ((other (nth target satchel--script-ops)))
      (when (eq (satchel-op-status other) 'running)
        (user-error "Cannot move an operation past a running operation")))
    (let ((ops (copy-sequence satchel--script-ops)))
      (cl-rotatef (nth index ops) (nth target ops))
      (setq satchel--script-ops ops))
    (satchel--queue-save)
    (satchel--preview-refresh)
    (message "Moved operation %s" (if (< delta 0) "up" "down"))))

(defun satchel-preview-move-op-up ()
  "Move the queued operation at point one step earlier."
  (interactive)
  (satchel--preview-move-op -1))

(defun satchel-preview-move-op-down ()
  "Move the queued operation at point one step later."
  (interactive)
  (satchel--preview-move-op +1))

(defun satchel-preview-retarget-op ()
  "Change the destination directory of the operation at point.
Only copy and move operations have a destination.  The new directory
must exist and the usual paste checks are applied.  Useful for
adjusting a failed operation, e.g. after a destination ran out of space.
The running operation cannot be retargeted."
  (interactive)
  (satchel--queue-writable)
  (let* ((op (satchel--preview-current-op))
         (id (satchel-op-id op))
         (type (satchel-op-type op)))
    (satchel--check-not-running op "retargeted")
    (unless (memq type '(copy move))
      (user-error "Only copy and move operations have a destination"))
    (let* ((old (satchel-op-dest op))
           (new (file-name-as-directory
                 (expand-file-name
                  (read-directory-name
                   (format "New destination for %s operation: " type)
                   old nil t)))))
      (when (equal new (file-name-as-directory (expand-file-name old)))
        (user-error "Destination unchanged"))
      ;; The executor may have started this operation while the
      ;; directory was being chosen; re-check before touching it.
      (let ((current (satchel--find-op id)))
        (unless current
          (user-error "Operation #%d is no longer queued" id))
        (satchel--check-not-running current "retargeted")
        (let ((files (satchel-op-files current)))
          (if (eq type 'copy)
              (satchel--check-paste files nil new)
            (satchel--check-paste nil files new)))
        (setf (satchel-op-dest current) new))
      (satchel--queue-save)
      (satchel--preview-refresh)
      (message "Retargeted %s operation to %s"
               type (abbreviate-file-name new)))))

(defun satchel-preview-toggle-status ()
  "Toggle the operation at point between `waiting' and `pending'.
A failed operation becomes `waiting'.  A running operation cannot be
toggled."
  (interactive)
  (satchel--queue-writable)
  (let* ((op (satchel--preview-current-op))
         (status (satchel-op-status op)))
    (satchel--check-not-running op "toggled")
    (pcase status
      ('waiting
       (setf (satchel-op-status op) 'pending))
      ('pending
       (setf (satchel-op-status op) 'waiting))
      ('failed
       (setf (satchel-op-status op) 'waiting
             (satchel-op-error op) nil))
      (_
       (user-error "Unknown operation status %S" status)))
    (satchel--queue-save)
    (satchel--preview-refresh)
    (message "Operation #%d is now %s"
             (satchel-op-id op) (satchel-op-status op))))

(defun satchel-preview-retry-op ()
  "Reset the failed operation at point to `pending' and restart.
If the executor is idle it starts immediately; otherwise the operation
is picked up by the round that is already running."
  (interactive)
  (satchel--queue-writable)
  (let ((op (satchel--preview-current-op)))
    (unless (eq (satchel-op-status op) 'failed)
      (user-error "Operation #%d is not failed" (satchel-op-id op)))
    (setf (satchel-op-status op) 'pending
          (satchel-op-error op) nil)
    (satchel--queue-save)
    (satchel--preview-refresh)
    (unless (satchel--script-running-p)
      (satchel--executor-ensure-running))
    (message "Retrying operation #%d" (satchel-op-id op))))

;; ---------------------------------------------------------------------
;; Queue commands: execute, stop, kill, clear, progress
;; ---------------------------------------------------------------------

(defun satchel--execute-queue (only-op)
  "Release waiting operations and start the executor.
ONLY-OP, when non-nil, releases just that operation."
  (satchel--queue-ensure-loaded)
  (satchel--queue-writable)
  (unless satchel--script-ops
    (user-error "Satchel queue is empty"))
  (when only-op
    (pcase (satchel-op-status only-op)
      ('running
       (user-error "Operation #%d is running" (satchel-op-id only-op)))
      ('failed
       (user-error "Operation #%d failed; retry it with `r' first"
                   (satchel-op-id only-op)))))
  (let* ((targets (if only-op
                      (and (eq (satchel-op-status only-op) 'waiting)
                           (list only-op))
                    (cl-remove-if-not
                     (lambda (op) (eq (satchel-op-status op) 'waiting))
                     satchel--script-ops)))
         (pending (satchel--first-pending-op))
         (running (satchel--script-running-p))
         (failed (satchel--count-status 'failed)))
    (unless (or targets pending running)
      (user-error "No waiting or pending operations%s"
                  (if (> failed 0)
                      "; retry failed operations with `r'" "")))
    (when (and running (null targets))
      (user-error "The satchel executor is already running"))
    (let* ((skip-note (if (> failed 0)
                          (format "%d failed operation(s) will be skipped.  "
                                  failed)
                        ""))
           (prompt
            (concat skip-note
                    (cond
                     (only-op
                      (format "Release operation #%d and run the queue? "
                              (satchel-op-id only-op)))
                     (running
                      (format "Release %d waiting operation(s) to the running executor? "
                              (length targets)))
                     (targets
                      (format "Release %d waiting operation(s) and run the queue? "
                              (length targets)))
                     (t
                      (format "Run %d pending operation(s) now? "
                              (satchel--count-status 'pending)))))))
      (unless (y-or-n-p prompt)
        (user-error "Execution cancelled")))
    ;; A process sentinel can run while the question is being answered.
    ;; Release only operations that are still waiting in the queue.
    (setq targets
          (cl-remove-if-not
           (lambda (op)
             (and (memq op satchel--script-ops)
                  (eq (satchel-op-status op) 'waiting)))
           targets))
    (dolist (op targets)
      (setf (satchel-op-status op) 'pending
            (satchel-op-error op) nil))
    (when targets
      (satchel--queue-save))
    (satchel--preview-refresh-if-open)
    (cond
     ((satchel--script-running-p)
      (message "Released %d operation(s); the running executor will pick them up"
               (length targets)))
     ((satchel--first-pending-op)
      (satchel--executor-ensure-running))
     (t
      (message "No pending satchel operations")))))

(defun satchel-script-execute ()
  "Release all `waiting' operations and start the executor if it is idle.
Asks for confirmation first.  The executor runs one operation at a time,
in queue order, and stops on the first failure."
  (interactive)
  (satchel--execute-queue nil))

(defun satchel-script-stop ()
  "Stop the satchel executor after the current operation finishes.
The running operation is not killed; it is allowed to complete.  No
further `pending' operation is started."
  (interactive)
  (if (satchel--script-running-p)
      (progn
        (setq satchel--executor-stop-requested t)
        (message "The satchel executor will stop after the current operation"))
    (message "The satchel executor is not running")))

(defun satchel-script-kill ()
  "Kill the running satchel operation and leave it `pending'.
Asks for confirmation.  The executor stops; press `x' (or `r') to run
the operation again when you are ready."
  (interactive)
  (let* ((proc (get-buffer-process satchel--execute-buffer))
         (op (and proc (process-live-p proc)
                  (process-get proc 'satchel-op))))
    (unless (and proc (process-live-p proc) op)
      (user-error "The satchel executor is not running"))
    (unless (y-or-n-p
             (format "Kill operation #%d and leave it pending? "
                     (satchel-op-id op)))
      (user-error "Cancelled"))
    ;; The operation can finish while the question is being answered;
    ;; never kill a process that is no longer the one we asked about.
    (unless (and (process-live-p proc)
                 (eq proc (get-buffer-process satchel--execute-buffer)))
      (user-error "The satchel operation finished while waiting; nothing was killed"))
    (process-put proc 'satchel-killed t)
    (setq satchel--executor-stop-requested t)
    (condition-case err
        (delete-process proc)
      (error
       (process-put proc 'satchel-killed nil)
       (user-error "Could not kill the satchel operation: %s"
                   (error-message-string err))))
    (message "Killed the current satchel operation")))

(defun satchel-shutdown ()
  "Kill the running operation without asking and wait for its cleanup.
The operation becomes `pending' again; the queue is saved by the sentinel."
  (when-let* ((proc (get-buffer-process satchel--execute-buffer))
              ((process-live-p proc)))
    (process-put proc 'satchel-killed t)
    (setq satchel--executor-stop-requested t)
    (delete-process proc)
    ;; The sentinel needs the event loop; wait up to 10 seconds for it.
    (with-timeout (10)
      (while satchel--script-start-time
        (accept-process-output nil 0.1)))))

(defun satchel-script-clear ()
  "Drop every queued operation.
Files are not touched.  Asks for confirmation, since it throws the
whole queue away, and refuses while the executor is running."
  (interactive)
  (satchel--queue-ensure-loaded)
  (satchel--queue-writable)
  (when (satchel--script-running-p)
    (user-error "The satchel executor is running; stop it before clearing the queue"))
  (if (null satchel--script-ops)
      (message "The satchel queue is already empty")
    (let ((count (length satchel--script-ops)))
      (unless (y-or-n-p (format "Drop all %d queued operation(s)? " count))
        (user-error "Cancelled"))
      ;; A sentinel may have changed the queue while the question was
      ;; being answered.
      (when (satchel--script-running-p)
        (user-error "The satchel executor started; stop it before clearing the queue"))
      (setq count (length satchel--script-ops))
      (let ((files (hash-table-keys (satchel--queued-file-set)))
            (packed (satchel--set (mapcar #'car satchel-stash))))
        (setq satchel--script-ops nil)
        (satchel--queue-save)
        (satchel--release-marks
         (cl-remove-if (lambda (f) (gethash f packed)) files)))
      (satchel--preview-refresh-if-open)
      (message "Cleared %d queued operation(s)" count))))

(defun satchel-queue-reload ()
  "Reload the queue from `satchel-queue-file'.
Refused while the executor is running.  After repairing a queue file
that failed to load, run this instead of restarting Emacs.  The queue
file is authoritative; mark characters for files that are no longer
queued or packed are removed."
  (interactive)
  (when (satchel--script-running-p)
    (user-error "The satchel executor is running; stop it before reloading the queue"))
  (satchel--queue-load)
  (setq satchel--queue-loaded t)
  (satchel--preview-refresh-if-open)
  (message "Reloaded %d satchel operation(s)" (length satchel--script-ops)))

(defun satchel-script-progress ()
  "Show the state of the satchel queue.
While the executor is running, jump to its live output in
`*satchel-execute*'; otherwise report the status counts."
  (interactive)
  (satchel--queue-ensure-loaded)
  (if (satchel--script-running-p)
      (progn
        (pop-to-buffer (get-buffer-create satchel--execute-buffer))
        (goto-char (point-max))
        (message "Satchel executor running: %s" (satchel--queue-summary)))
    (message "Satchel %s" (satchel--queue-summary))))

(defun satchel--kill-emacs-query ()
  "Ask before quitting Emacs while the satchel executor is running.
The queue itself is persisted, so a queue that is merely waiting for
`x' does not need a prompt.  A killed `running' operation is downgraded
to `pending' the next time the queue is loaded."
  (if (satchel--script-running-p)
      (yes-or-no-p "A satchel operation is still running and will be killed.  Quit anyway? ")
    t))

(add-hook 'kill-emacs-query-functions #'satchel--kill-emacs-query)

(defun satchel--kill-emacs-cleanup ()
  "Stop the running operation, then release the executor lock.
Runs from `kill-emacs-hook', including on SIGTERM.  The order matters:
the sentinel must save the queue before the lock is released.
`satchel--lock-release' is a no-op unless this Emacs owns the lock."
  (ignore-errors (satchel-shutdown))
  (satchel--lock-release))

(add-hook 'kill-emacs-hook #'satchel--kill-emacs-cleanup)

;; ---------------------------------------------------------------------
;; Queue actions
;; ---------------------------------------------------------------------

(defun satchel--outside-dir (files dir)
  "Return the members of FILES that do not already live directly in DIR."
  (let ((dir (file-name-as-directory (expand-file-name dir))))
    (cl-remove-if
     (lambda (f)
       (equal (file-name-directory (directory-file-name (expand-file-name f)))
              dir))
     files)))

(defun satchel--base-name (file)
  "Return the last component of FILE, also for directories."
  (file-name-nondirectory (directory-file-name file)))

(defun satchel--real-directory-p (file)
  "Return non-nil if FILE is a directory and not a symlink to one."
  (and (file-directory-p file) (not (file-symlink-p file))))

(defun satchel--check-paste (copies cuts dest)
  "Signal a `user-error' if pasting COPIES and CUTS into DEST is unsafe.
Refuses: two files with the same name (the later would silently
overwrite the earlier), a directory pasted into itself, a file landing
on a directory or the other way round, and a directory moved onto an
existing directory (`mv' fails there while rsync would merge)."
  (let ((seen (make-hash-table :test 'equal)))
    (dolist (f (append copies cuts))
      (let* ((name (satchel--base-name f))
             (target (expand-file-name name dest)))
        (when (gethash name seen)
          (user-error "Two packed files are both named `%s'" name))
        (puthash name t seen)
        (when (and (satchel--real-directory-p f)
                   (file-in-directory-p dest f))
          (user-error "Cannot paste directory `%s' into itself" name))
        (when (or (file-exists-p target) (file-symlink-p target))
          (let ((src-dir (satchel--real-directory-p f))
                (dst-dir (satchel--real-directory-p target)))
            (cond
             ((not (eq (and src-dir t) (and dst-dir t)))
              (user-error "`%s' already exists in the destination as a different kind of file"
                          name))
             ((and src-dir (member f cuts))
              (user-error "Directory `%s' already exists in the destination; moving onto it is not supported (copy it, or remove the target)"
                          name)))))))))

(defun satchel--paste-enqueue (entries)
  "Append ENTRIES to the queue and save once.
Each entry is (TYPE FILES DEST).  If anything fails, restore the
in-memory queue and `satchel--next-id' so memory and disk stay in sync."
  (let ((old-ops satchel--script-ops)
        (old-next satchel--next-id))
    (condition-case err
        (progn
          (dolist (entry entries)
            (satchel--enqueue-op-no-save
             (nth 0 entry) (nth 1 entry) (nth 2 entry)))
          (satchel--queue-save))
      (error
       (setq satchel--script-ops old-ops
             satchel--next-id old-next)
       (signal (car err) (cdr err))))))

(defun satchel--paste (split)
  "Deliver the satchel into the current directory, then empty it.
When SPLIT is non-nil, queue one operation per file; otherwise queue at
most one copy operation and one move operation for the whole batch.
Files that already live in this directory are skipped."
  (unless (derived-mode-p 'dired-mode)
    (user-error "Run this from a Dired buffer"))
  (unless satchel-stash
    (user-error "Satchel is empty"))
  (let* ((dest (dired-current-directory))
         (all (mapcar #'car satchel-stash))
         (copies (satchel--outside-dir (satchel--stash-files 'copy) dest))
         (cuts (satchel--outside-dir (satchel--stash-files 'cut) dest))
         (skipped (let ((used (satchel--set (append copies cuts))))
                    (cl-remove-if (lambda (f) (gethash f used)) all))))
    (unless (or copies cuts)
      (user-error "Everything in the satchel is already in this directory"))
    ;; Check the whole batch before creating any operation: splitting
    ;; afterwards must not lose the duplicate-name and destination checks.
    (satchel--check-eligible (append copies cuts))
    (satchel--check-paste copies cuts dest)
    (let* ((entries
            (if split
                (append
                 (mapcar (lambda (f) (list 'copy (list f) dest)) copies)
                 (mapcar (lambda (f) (list 'move (list f) dest)) cuts))
              (delq nil
                    (list (and copies (list 'copy copies dest))
                          (and cuts (list 'move cuts dest))))))
           (nops (length entries))
           (nfiles (+ (length copies) (length cuts))))
      (satchel--paste-enqueue entries)
      (message "Queued %d operation%s for %d file%s to %s"
               nops (if (= nops 1) "" "s")
               nfiles (if (= nfiles 1) "" "s")
               dest))
    ;; Skipped files have nothing queued, so their mark goes away too.
    (satchel--release-marks skipped)
    (setq satchel-stash nil)
    ;; Repaint: the pasted files are no longer in the satchel, so their
    ;; mark now shows as queued instead of packed.
    (satchel--paint-in-all-buffers satchel-persistent-marks)
    (satchel--preview-refresh-if-open)))

(defun satchel-action-paste ()
  "Deliver the satchel into the current directory, one op per file."
  (interactive)
  (satchel--paste t))

(defun satchel-action-paste-merged ()
  "Deliver the satchel into the current directory as whole batches.
Queue at most one copy operation and one move operation, instead of one
operation per file."
  (interactive)
  (satchel--paste nil))

(defun satchel-action-flag-deletion ()
  "Flag the file at point for deletion and queue the delete operation.
The delete is queued immediately (as `waiting'), so flagging files
across several Dired buffers is all recorded.  The `D' flag is also
recorded so it survives tab switches; it is cleared once the operation
succeeds (or the file is unmarked)."
  (interactive)
  (unless (derived-mode-p 'dired-mode)
    (user-error "Run this from a Dired buffer"))
  (let ((file (dired-get-filename nil t)))
    (unless file
      (user-error "No file at point"))
    (satchel--check-eligible (list file) (dired-current-directory))
    ;; Fail now, not when the operation starts, if trashing is wanted
    ;; but impossible.
    (satchel--trash-command)
    (satchel--enqueue-op 'delete (list file))
    (message "Queued %s for %s"
             (if delete-by-moving-to-trash "TRASH" "DELETE")
             (file-name-nondirectory file))
    (satchel--preview-refresh-if-open)
    ;; Flag first: `dired-flag-file-deletion' rewrites the marker column,
    ;; so painting before it would lose the face of the `D'.
    (dired-flag-file-deletion 1)
    (satchel--record-mark file dired-del-marker)
    ;; Every buffer showing this file, so none looks "unmarked".
    (satchel--mark-in-all-buffers (list file) dired-del-marker)))

(defun satchel-action-execute ()
  "Run the queued satchel operations.
Dired entry point for `satchel-script-execute'."
  (interactive)
  (unless (derived-mode-p 'dired-mode)
    (user-error "Run this from a Dired buffer"))
  (satchel-script-execute))

;; ---------------------------------------------------------------------
;; Transient menu
;; ---------------------------------------------------------------------

(transient-define-prefix satchel-transient ()
  "Satchel queue management menu."
  ["Satchel queue"
   :if-derived 'dired-mode
   ("v" "Progress"                    satchel-script-progress)
   ("s" "Queue preview"               satchel-preview-open)
   ("x" "Release and execute"         satchel-action-execute)
   ("c" "Clear queue"                 satchel-script-clear)
   ("y" "Empty satchel"               satchel-unpack)]
  ["Actions"
   ("q" "Quit" transient-quit-all)])

;; ---------------------------------------------------------------------
;; Incoming hints in the destination directory
;; ---------------------------------------------------------------------
;;
;; While a copy/move operation is still in the queue, its destination
;; Dired buffer shows one virtual "incoming" line per file (an overlay
;; after the `total' line; the buffer text is never modified).  The hints
;; disappear when the operation leaves the queue.  They are redrawn from
;; advice on `satchel--queue-save', `satchel--queue-load' and
;; `satchel--executor-update-progress' (throttled, visible buffers only),
;; so no existing function needs to know about them.

(defcustom satchel-show-incoming t
  "Non-nil: show queued copy/move targets in the destination Dired buffer.
The hints are overlays (virtual lines); they never change the buffer."
  :type 'boolean
  :group 'dired-satchel)

(defcustom satchel-incoming-max-lines 12
  "Maximum number of incoming hint lines per directory."
  :type 'integer
  :group 'dired-satchel)

(defface satchel-incoming-face
  '((t :inherit satchel-queued-file-face :slant italic))
  "Face of the incoming file lines in the destination directory."
  :group 'dired-satchel)

(defvar satchel--last-incoming-refresh nil
  "Time of the last progress-driven incoming-hint redraw, or nil.")

(defun satchel--incoming-index ()
  "Return a hash: destination dir -> list of (NAME . OP), in queue order."
  (let ((index (make-hash-table :test 'equal)))
    (dolist (op satchel--script-ops)
      (when (memq (satchel-op-type op) '(copy move))
        (let ((dest (satchel-op-dest op)))
          (dolist (f (satchel-op-files op))
            (push (cons (satchel--base-name f) op)
                  (gethash dest index))))))
    (maphash (lambda (k v) (puthash k (nreverse v) index)) index)
    index))

(defun satchel--incoming-anchor (dir)
  "Return (BEG . END) of the line after which DIR's hints are shown, or nil.
This is the `total' line when present, else the directory header line."
  (save-excursion
    (when (dired-goto-subdir dir)
      (let ((bol (line-beginning-position))
            (eol (line-end-position)))
        (forward-line 1)
        (unless (or (eobp) (ignore-errors (dired-move-to-filename)))
          (when (< (line-beginning-position) (line-end-position))
            (setq bol (line-beginning-position)
                  eol (line-end-position))))
        (cons bol eol)))))

(defun satchel--incoming-text (entries)
  "Return the after-string showing ENTRIES, a list of (NAME . OP)."
  (let* ((shown (seq-take entries satchel-incoming-max-lines))
         (more (- (length entries) (length shown)))
         (lines
          (mapcar
           (lambda (e)
             (let ((op (cdr e)))
               (concat
                "  "
                (propertize (concat "⇣ " (satchel--sanitize-comment (car e)))
                            'face 'satchel-incoming-face)
                "  ("
                (symbol-name (satchel-op-type op))
                " · "
                (satchel--preview-status-label op)
                ")")))
           shown)))
    (when (> more 0)
      (setq lines (append lines
                          (list (propertize (format "  ⇣ +%d more" more)
                                            'face 'shadow)))))
    (concat "\n" (mapconcat #'identity lines "\n"))))

(defun satchel--paint-incoming (&optional index)
  "Draw incoming hints in the current Dired buffer.
INDEX is the result of `satchel--incoming-index'; computed if nil."
  (when (derived-mode-p 'dired-mode)
    (remove-overlays (point-min) (point-max) 'satchel-incoming t)
    (when (and satchel-show-incoming satchel--script-ops)
      (let ((index (or index (satchel--incoming-index))))
        (when (> (hash-table-count index) 0)
          (dolist (sub dired-subdir-alist)
            (let ((dir (car sub)))
              (when-let* ((entries (gethash dir index))
                          (anchor (satchel--incoming-anchor dir)))
                (let ((ov (make-overlay (car anchor) (cdr anchor))))
                  (overlay-put ov 'satchel-incoming t)
                  (overlay-put ov 'evaporate t)
                  (overlay-put ov 'after-string
                               (satchel--incoming-text entries)))))))))))

(defun satchel--paint-incoming-in-all-buffers (&optional visible-only)
  "Redraw incoming hints in Dired buffers, sharing one index.
With VISIBLE-ONLY, skip buffers that are not displayed."
  (let ((index (and satchel--script-ops (satchel--incoming-index))))
    (dolist (buf (buffer-list))
      (when (or (not visible-only) (get-buffer-window buf 'visible))
        (with-current-buffer buf
          (when (derived-mode-p 'dired-mode)
            (ignore-errors (satchel--paint-incoming index))))))))

;; Redraw after a Dired buffer is built or reverted.
(add-hook 'dired-after-readin-hook #'satchel--paint-incoming)

;; Redraw whenever the queue is saved (paste, start, finish, failure,
;; delete, reorder, retarget, toggle, clear, ...).
(defun satchel--incoming-after-save (&rest _)
  "Refresh incoming hints after the queue was saved."
  (satchel--paint-incoming-in-all-buffers))
(advice-add 'satchel--queue-save :after #'satchel--incoming-after-save)

;; Redraw after `satchel-queue-reload' and the initial load.
(defun satchel--incoming-after-load (&rest _)
  "Refresh incoming hints after the queue was loaded from disk."
  (satchel--paint-incoming-in-all-buffers))
(advice-add 'satchel--queue-load :after #'satchel--incoming-after-load)

;; Live progress: throttled, visible buffers only.  Hidden buffers are
;; fully redrawn at the next queue save or revert.
(defun satchel--incoming-after-progress (&rest _)
  "Redraw incoming hints in visible buffers, at most every 0.5 s."
  (when (and satchel-show-incoming
             (or (null satchel--last-incoming-refresh)
                 (>= (float-time (time-since satchel--last-incoming-refresh))
                     satchel--progress-refresh-interval)))
    (setq satchel--last-incoming-refresh (current-time))
    (satchel--paint-incoming-in-all-buffers t)))
(advice-add 'satchel--executor-update-progress
            :after #'satchel--incoming-after-progress)


;; ---------------------------------------------------------------------
;; Load the persisted queue
;; ---------------------------------------------------------------------

;; Loading the package reads the queue exactly once.  A broken or newer
;; queue file must not break Emacs startup: warn, keep the in-memory
;; queue empty, and refuse to overwrite the file until it is fixed.
(satchel--queue-ensure-loaded)

(provide 'dired-satchel)
;;; dired-satchel.el ends here
