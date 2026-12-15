;;; hazkey.el --- Native Emacs client for hazkey-server -*- lexical-binding: t -*-

;; This file is part of hazkey (https://github.com/7ka-hiira/hazkey).

;;; Commentary:

;; A minor mode that talks directly to a dedicated hazkey-server process
;; over its native Unix-domain-socket protocol, the way mozc.el talks to
;; mozc_server, instead of going through fcitx5. This spawns its own
;; `hazkey-server --instance=emacs' process on its own socket, separate
;; from any instance fcitx5-hazkey manages, so the two never fight over
;; the same connection; the cost is that the dictionary/Zenzai model gets
;; loaded into memory twice if both are running.
;;
;; v1/MVP scope: each conversion is atomic (picking a candidate commits
;; the whole composing text and resets, unlike fcitx5-hazkey's
;; segment-by-segment prefix conversion); there's no
;; `register-input-method'/`toggle-input-method' integration yet, no
;; mode-line "あ" indicator beyond the lighter, and the Shift-alone
;; direct-input toggle isn't wired up. Enable/disable with `hazkey-mode'.

;;; Code:

(require 'subr-x)
(require 'pcase)
(require 'cl-lib)

(defgroup hazkey nil
  "Native Emacs client for hazkey-server."
  :group 'leim)

(defcustom hazkey-server-executable "hazkey-server"
  "Name or path of the hazkey-server executable to spawn."
  :type 'string
  :group 'hazkey)

(defcustom hazkey-candidates-per-page 3
  "How many candidates to show at once in the inline candidate list."
  :type 'integer
  :group 'hazkey)

(defgroup hazkey-faces nil
  "Faces for hazkey-mode."
  :group 'hazkey)

(defface hazkey-preedit-face
  '((t :underline t))
  "Face for the (non-cursor) part of the preedit."
  :group 'hazkey-faces)

(defface hazkey-preedit-selected-face
  '((((class color) (background dark)) (:foreground "white" :background "brown"))
    (((class color) (background light)) (:foreground "white" :background "brown"))
    (t (:inverse-video t)))
  "Face for the character under the cursor within the preedit."
  :group 'hazkey-faces)

(defface hazkey-cand-overlay-focused-face
  '((((class color) (background dark)) (:foreground "#191970" :background "#ffa500"))
    (((class color) (background light)) (:foreground "#0f0f0f" :background "#ffa500"))
    (t (:inverse-video t)))
  "Face for the focused candidate in the overlay candidate window."
  :group 'hazkey-faces)

(defface hazkey-cand-overlay-odd-face
  '((((class color) (background dark)) (:foreground "#fffacd" :background "#27408b"))
    (((class color) (background light)) (:foreground "#0f0f0f" :background "#bfefff"))
    (t (:underline t)))
  "Face for candidates on odd rows in the overlay candidate window."
  :group 'hazkey-faces)

(defface hazkey-cand-overlay-even-face
  '((((class color) (background dark)) (:foreground "#fffacd" :background "#27408b"))
    (((class color) (background light)) (:foreground "#0f0f0f" :background "#bfefff"))
    (t (:underline t)))
  "Face for candidates on even rows in the overlay candidate window."
  :group 'hazkey-faces)

(defface hazkey-cand-overlay-footer-face
  '((((class color) (background dark)) (:foreground "#fffacd" :background "#4169e1"))
    (((class color) (background light)) (:foreground "#0f0f0f" :background "#b0e2ff"))
    (t (:inverse-video t)))
  "Face for the footer line (\"N/total\") of the overlay candidate window."
  :group 'hazkey-faces)

(defcustom hazkey-server-instance "emacs"
  "Instance name passed as --instance=NAME when spawning hazkey-server.

This keeps our dedicated process's socket and lock file separate from
any instance fcitx5-hazkey is managing, so the two coexist instead of
one kicking the other off its connection."
  :type 'string
  :group 'hazkey)

;;; Wire protocol: 4-byte big-endian length prefix + raw protobuf bytes,
;;; one request/response pair per round trip, over a Unix domain socket.
;;; See protocol/base.proto and protocol/commands.proto in the hazkey
;;; repo for the message/field-number catalog this mirrors.

(defun hazkey--pb-encode-varint (n)
  "Encode non-negative integer N as a protobuf varint, as a unibyte string."
  (let ((bytes nil))
    (while (>= n 128)
      (push (logior (logand n #x7f) #x80) bytes)
      (setq n (ash n -7)))
    (push n bytes)
    (apply #'unibyte-string (nreverse bytes))))

(defun hazkey--pb-encode-int32 (n)
  "Encode possibly-negative int32 N using protobuf's plain `int32' rule:
sign-extend to 64 bits, then varint-encode as unsigned."
  (hazkey--pb-encode-varint (if (< n 0) (+ n (ash 1 64)) n)))

(defun hazkey--pb-tag (field-number wire-type)
  (hazkey--pb-encode-varint (logior (ash field-number 3) wire-type)))

(defun hazkey--pb-varint-field (field-number n)
  (concat (hazkey--pb-tag field-number 0) (hazkey--pb-encode-varint n)))

(defun hazkey--pb-int32-field (field-number n)
  (concat (hazkey--pb-tag field-number 0) (hazkey--pb-encode-int32 n)))

(defun hazkey--pb-bool-field (field-number b)
  (hazkey--pb-varint-field field-number (if b 1 0)))

(defun hazkey--pb-string-field (field-number s)
  (let ((bytes (encode-coding-string s 'utf-8)))
    (concat (hazkey--pb-tag field-number 2)
            (hazkey--pb-encode-varint (length bytes))
            bytes)))

(defun hazkey--pb-embedded-field (field-number inner-bytes)
  "Wrap already-encoded submessage INNER-BYTES as embedded FIELD-NUMBER.
Used both for real submessages and for the empty request messages
(NewComposingText, DeleteLeft, DeleteRight), which serialize as a
zero-length embedded message."
  (concat (hazkey--pb-tag field-number 2)
          (hazkey--pb-encode-varint (length inner-bytes))
          inner-bytes))

(defun hazkey--pb-decode-varint (bytes pos)
  "Decode a varint from unibyte string BYTES at POS. Return (VALUE . NEW-POS)."
  (let ((result 0) (shift 0) (p pos) byte)
    (catch 'done
      (while t
        (setq byte (aref bytes p))
        (setq result (logior result (ash (logand byte #x7f) shift)))
        (setq p (1+ p))
        (setq shift (+ shift 7))
        (when (= (logand byte #x80) 0)
          (throw 'done (cons result p)))))))

(defun hazkey--pb-parse (bytes)
  "Parse unibyte string BYTES into an alist of (FIELD-NUMBER . VALUES).
Each value is an integer for a varint (wire type 0) field, or a unibyte
substring for a length-delimited (wire type 2) field. Order within a
field's VALUES list matches encounter order, for repeated fields."
  (let ((pos 0) (len (length bytes)) (fields nil))
    (while (< pos len)
      (pcase-let ((`(,tag . ,p1) (hazkey--pb-decode-varint bytes pos)))
        (let ((field-number (ash tag -3))
              (wire-type (logand tag 7)))
          (pcase wire-type
            (0 (pcase-let ((`(,val . ,p2) (hazkey--pb-decode-varint bytes p1)))
                 (push val (alist-get field-number fields))
                 (setq pos p2)))
            (2 (pcase-let ((`(,vlen . ,p2) (hazkey--pb-decode-varint bytes p1)))
                 (push (substring bytes p2 (+ p2 vlen)) (alist-get field-number fields))
                 (setq pos (+ p2 vlen))))
            (_ (error "hazkey: unsupported protobuf wire type %d" wire-type))))))
    (dolist (entry fields) (setcdr entry (nreverse (cdr entry))))
    fields))

(defun hazkey--pb-get-int (fields field-number)
  (car (alist-get field-number fields)))

(defun hazkey--pb-get-string (fields field-number)
  (let ((v (car (alist-get field-number fields))))
    (when v (decode-coding-string v 'utf-8))))

(defun hazkey--parse-candidates-result (bytes)
  "Return CandidatesResult's `candidates' field as a flat list of plists.
v1 doesn't use live_text/live_text_index/page_size, so those aren't
surfaced here."
  (let ((fields (hazkey--pb-parse bytes)))
    (mapcar (lambda (cb)
              (let ((cfields (hazkey--pb-parse cb)))
                (list :text (hazkey--pb-get-string cfields 1)
                      :sub-hiragana (hazkey--pb-get-string cfields 2))))
            (alist-get 1 fields))))

(defun hazkey--parse-response (bytes)
  "Parse a ResponseEnvelope from BYTES into a plist."
  (let* ((fields (hazkey--pb-parse bytes))
         (candidates-bytes (car (alist-get 4 fields))))
    (list :status (hazkey--pb-get-int fields 1)
          :error-message (hazkey--pb-get-string fields 2)
          :text (hazkey--pb-get-string fields 3)
          :candidates (when candidates-bytes
                        (hazkey--parse-candidates-result candidates-bytes)))))

(defconst hazkey--status-success 1)

;;; Request builders. Field numbers below must match protocol/base.proto's
;;; RequestEnvelope oneof exactly, since the wire format carries no names.

(defun hazkey--build-new-composing-text ()
  (hazkey--pb-embedded-field 1 ""))

(defun hazkey--build-input-char (text)
  (hazkey--pb-embedded-field 3 (hazkey--pb-string-field 1 text)))

(defun hazkey--build-move-cursor (offset)
  (hazkey--pb-embedded-field 5 (hazkey--pb-int32-field 1 offset)))

(defun hazkey--build-prefix-complete (index)
  (hazkey--pb-embedded-field 6 (hazkey--pb-int32-field 1 index)))

(defun hazkey--build-delete-left ()
  (hazkey--pb-embedded-field 7 ""))

(defun hazkey--build-delete-right ()
  (hazkey--pb-embedded-field 8 ""))

(defun hazkey--build-get-composing-string ()
  "Request the composing text as hiragana (CharType.HIRAGANA = 0)."
  (hazkey--pb-embedded-field
   9 (concat (hazkey--pb-varint-field 1 0) (hazkey--pb-string-field 2 ""))))

(defun hazkey--build-get-candidates (is-suggest)
  (hazkey--pb-embedded-field 11 (hazkey--pb-bool-field 1 is-suggest)))

;;; Transport

(defvar hazkey--process nil
  "Network process connected to our dedicated hazkey-server instance.")
(defvar hazkey--server-process nil
  "The hazkey-server subprocess we spawned, if any.")
(defvar hazkey--recv-buffer ""
  "Unibyte bytes received from `hazkey--process' but not yet consumed.")

(defun hazkey--socket-path ()
  "Path of our dedicated hazkey-server's socket.
Mirrors hazkey-server's own HazkeyServer.init() path construction, since
that is the side that actually creates the socket file."
  (let ((dir (or (getenv "XDG_RUNTIME_DIR")
                 (format "/tmp/hazkey-runtime-%d" (user-uid)))))
    (expand-file-name
     (format "hazkey-server.%d.%s.sock" (user-uid) hazkey-server-instance)
     dir)))

(defun hazkey--process-filter (_proc chunk)
  (setq hazkey--recv-buffer (concat hazkey--recv-buffer chunk)))

(defun hazkey--try-connect ()
  "Try to connect to our dedicated hazkey-server socket.
Return non-nil and set `hazkey--process' on success."
  (when (and hazkey--process (process-live-p hazkey--process))
    (delete-process hazkey--process))
  (setq hazkey--process nil
        hazkey--recv-buffer "")
  (condition-case nil
      (progn
        (setq hazkey--process
              (make-network-process
               :name "hazkey"
               :family 'local
               :service (hazkey--socket-path)
               :coding 'binary
               :filter #'hazkey--process-filter
               ;; Don't ask "Active processes exist; kill them and exit
               ;; anyway?" on quit: this socket connection is ours to drop,
               ;; and `hazkey--kill-server-process-on-exit' already stops
               ;; the server itself on exit.
               :noquery t))
        t)
    (file-error nil)))

(defun hazkey--ensure-server ()
  "Make sure `hazkey--process' is connected, spawning a dedicated
hazkey-server process first if nothing is listening yet.

Does nothing if already connected: `hazkey--try-connect' always tears
down and replaces any existing connection, so this must stay idempotent
across repeated calls (once per request) or every request would reset
the link and race the previous one's response."
  (unless (and hazkey--process (process-live-p hazkey--process))
    (unless (hazkey--try-connect)
      (setq hazkey--server-process
            (start-process "hazkey-server-emacs" "*hazkey-server-emacs*"
                            hazkey-server-executable
                            (concat "--instance=" hazkey-server-instance)))
      ;; Don't ask "Active processes exist; kill them and exit anyway?" on
      ;; quit: `hazkey--kill-server-process-on-exit' (on `kill-emacs-hook')
      ;; already shuts this down cleanly, so the question is moot.
      (set-process-query-on-exit-flag hazkey--server-process nil)
      (let ((attempts 0))
        (while (and (not (hazkey--try-connect)) (< attempts 30))
          (sleep-for 0.1)
          (setq attempts (1+ attempts)))
        (unless (process-live-p hazkey--process)
          (error "hazkey: failed to connect to hazkey-server after starting it"))))))

(defun hazkey--kill-server-process-on-exit ()
  "Stop our dedicated hazkey-server process when Emacs exits, so it
doesn't linger as an orphan process (with the dictionary/Zenzai model
still loaded) after the Emacs session that spawned it is gone.

SIGTERM rather than `delete-process' (which would SIGKILL): the server
handles SIGTERM by saving learning data before exiting."
  (when (process-live-p hazkey--server-process)
    (signal-process hazkey--server-process 'SIGTERM)))

(add-hook 'kill-emacs-hook #'hazkey--kill-server-process-on-exit)

(defun hazkey--encode-uint32-be (n)
  (unibyte-string (logand (ash n -24) #xff) (logand (ash n -16) #xff)
                   (logand (ash n -8) #xff) (logand n #xff)))

(defun hazkey--decode-uint32-be (s)
  (logior (ash (aref s 0) 24) (ash (aref s 1) 16) (ash (aref s 2) 8) (aref s 3)))

(defun hazkey--read-frame (timeout)
  "Block until a full length-prefixed frame has arrived, then remove and
return its payload bytes from `hazkey--recv-buffer'."
  (let ((deadline (+ (float-time) timeout)))
    (while (and (< (length hazkey--recv-buffer) 4) (< (float-time) deadline))
      (accept-process-output hazkey--process 0.1))
    (when (< (length hazkey--recv-buffer) 4)
      (error "hazkey: timed out waiting for response length"))
    (let ((len (hazkey--decode-uint32-be hazkey--recv-buffer)))
      (while (and (< (length hazkey--recv-buffer) (+ 4 len)) (< (float-time) deadline))
        (accept-process-output hazkey--process 0.1))
      (when (< (length hazkey--recv-buffer) (+ 4 len))
        (error "hazkey: timed out waiting for response body"))
      (prog1 (substring hazkey--recv-buffer 4 (+ 4 len))
        (setq hazkey--recv-buffer (substring hazkey--recv-buffer (+ 4 len)))))))

(defun hazkey--transact (envelope-bytes)
  "Send ENVELOPE-BYTES (an encoded RequestEnvelope) and return the
parsed ResponseEnvelope plist."
  (hazkey--ensure-server)
  (process-send-string hazkey--process (hazkey--encode-uint32-be (length envelope-bytes)))
  (process-send-string hazkey--process envelope-bytes)
  (let ((resp (hazkey--parse-response (hazkey--read-frame 5.0))))
    (unless (eq (plist-get resp :status) hazkey--status-success)
      (message "hazkey: server error: %s" (plist-get resp :error-message)))
    resp))

(defun hazkey--req-new-composing-text ()
  (hazkey--transact (hazkey--build-new-composing-text)))

(defun hazkey--req-input-char (text)
  (hazkey--transact (hazkey--build-input-char text)))

(defun hazkey--req-delete-left ()
  (hazkey--transact (hazkey--build-delete-left)))

(defun hazkey--req-get-composing-string ()
  (hazkey--transact (hazkey--build-get-composing-string)))

(defun hazkey--req-get-candidates (is-suggest)
  (hazkey--transact (hazkey--build-get-candidates is-suggest)))

(defun hazkey--req-prefix-complete (index)
  (hazkey--transact (hazkey--build-prefix-complete index)))

;;; Display. Ported from emacs-mozc's (google/mozc, src/unix/emacs/mozc.el)
;;; overlay-based preedit/candidate-box renderer: it emulates a floating
;;; box using plain overlays (no child-frame/posframe dependency) by
;;; temporarily inserting invisible placeholder characters and covering
;;; them with overlays carrying 'display/face properties, with manual
;;; pixel-position math (posn-at-point/posn-x-y) to find where to draw.
;;; Only the renderer is ported; hazkey's own IPC/transport layer above
;;; is unrelated to mozc.el's (incompatible) session/helper-process
;;; protocol and is untouched.

;;;; Macros

(defmacro hazkey--with-undo-list-unchanged (&rest body)
  "Evaluate BODY forms without changing the undo list."
  `(let ((buffer-undo-list t))
     ,@body))

(defmacro hazkey--with-buffer-modified-p-unchanged (&rest body)
  "Evaluate BODY forms without changing the buffer modified status."
  `(let ((buffer-modified (buffer-modified-p)))
     (unwind-protect
         (progn ,@body)
       (if (and (not buffer-modified) (buffer-modified-p))
           (restore-buffer-modified-p nil)))))

(define-error 'hazkey-draw-error "hazkey: drawing error")

;;;; Modifications on the buffer

(defvar hazkey--buffer-placeholder-char ?*
  "The default character to be used as a placeholder of overlays.")

(defmacro hazkey--buffer-placeholder-setq (symbol &rest args)
  "Insert a placeholder and store its region in SYMBOL."
  `(progn
     (hazkey--buffer-delete-region ,symbol)
     (setq ,symbol (hazkey--buffer-insert ,@args))))

(defmacro hazkey--buffer-placeholder-push-char (symbol &optional character count)
  "Insert a placeholder and add its region to SYMBOL."
  `(push (hazkey--buffer-insert-char ,character ,count) ,symbol))

(defmacro hazkey--buffer-placeholder-delete (symbol)
  "Delete a placeholder pointed to by SYMBOL. SYMBOL is set to nil after."
  `(progn
     (hazkey--buffer-delete-region ,symbol)
     (setq ,symbol nil)))

(defmacro hazkey--buffer-placeholder-delete-all (symbol)
  "Delete all placeholders in SYMBOL. SYMBOL is set to nil after."
  `(progn
     (hazkey--buffer-delete-all-regions ,symbol)
     (setq ,symbol nil)))

(defun hazkey--buffer-insert (&rest args)
  "Insert ARGS (strings/characters) without touching the undo list.
Return a cons of markers spanning the inserted text."
  (let ((beg (point-marker)))
    (hazkey--with-buffer-modified-p-unchanged
     (hazkey--with-undo-list-unchanged
      (if args (apply #'insert args) (insert hazkey--buffer-placeholder-char))))
    (cons beg (point-marker))))

(defun hazkey--buffer-insert-char (&optional character count)
  "Insert COUNT copies of CHARACTER without touching the undo list.
Return a cons of markers spanning the inserted text."
  (let ((beg (point-marker)))
    (hazkey--with-undo-list-unchanged
     (insert-char (or character hazkey--buffer-placeholder-char) (or count 1)))
    (cons beg (point-marker))))

(defun hazkey--buffer-delete-region (region)
  "Delete the text in REGION (a cons of markers), if any."
  (when region
    (hazkey--with-buffer-modified-p-unchanged
     (hazkey--with-undo-list-unchanged
      (delete-region (car region) (cdr region))))))

(defun hazkey--buffer-delete-all-regions (regions)
  (mapc #'hazkey--buffer-delete-region regions))

;;;; Utilities for position and window coordinates

(defvar hazkey--cached-header-line-height nil "Cached height of the header line.")

(defun hazkey--posn-at-point (&optional pos window)
  "Like `posn-at-point', fixed for terminals at the start of a wrapped line."
  (let ((posn (posn-at-point pos window)))
    (if window-system
        posn
      (let* ((pos (cond ((numberp pos) pos)
                        ((markerp pos) (marker-position pos))
                        (t (point))))
             (posn-next (posn-at-point (1+ pos) window))
             (row (cdr (posn-actual-col-row posn)))
             (row-next (cdr (posn-actual-col-row posn-next))))
        (if (or (= pos (line-end-position))
                (listp row) (listp row-next) (= row row-next)
                (eq (car (posn-actual-col-row posn-next)) 0))
            posn
          (setcar (nthcdr 5 posn) pos)
          (setcar (nth 6 posn) 0)
          (setcdr (nth 6 posn) (cdr (nth 6 posn-next)))
          (setcar (nth 2 posn) 0)
          (setcdr (nth 2 posn) (cdr (nth 2 posn-next)))
          posn)))))

(defsubst hazkey--posn-col (position) (car (posn-actual-col-row position)))
(defsubst hazkey--posn-row (position) (cdr (posn-actual-col-row position)))
(defsubst hazkey--posn-x (position) (car (posn-x-y position)))

(defsubst hazkey--posn-y (position)
  "Y offset from the top of the buffer area, including header/tab lines."
  (let ((y (cdr (posn-x-y position))))
    (cond ((fboundp #'window-tab-line-height)
           (+ y (window-tab-line-height) (window-header-line-height)))
          ((or (null header-line-format) (<= emacs-major-version 23)) y)
          (t (+ y (or hazkey--cached-header-line-height
                      (setq hazkey--cached-header-line-height
                            (hazkey--header-line-height))
                      0))))))

(defsubst hazkey--window-width (&optional window)
  "Return the width of WINDOW in pixels."
  (let ((rect (window-inside-pixel-edges window)))
    (- (nth 2 rect) (nth 0 rect))))

(defun hazkey--header-line-height ()
  (let ((posn (posn-at-x-y 0 0)))
    (if (eq (posn-area posn) 'header-line)
        (cdr (posn-object-width-height posn)))))

;;;; Preedit overlay

(defvar hazkey--preedit-in-session-flag nil
  "Non-nil means the current buffer has a live preedit session.")
(make-variable-buffer-local 'hazkey--preedit-in-session-flag)

(defvar hazkey--preedit-point-origin nil
  "Marker at the insertion point of the current composing text.")
(make-variable-buffer-local 'hazkey--preedit-point-origin)

(defvar hazkey--preedit-posn-origin nil
  "Cached `hazkey--posn-at-point' result at `hazkey--preedit-point-origin'.")
(make-variable-buffer-local 'hazkey--preedit-posn-origin)

(defvar hazkey--preedit-overlay nil "Overlay which shows the preedit.")
(make-variable-buffer-local 'hazkey--preedit-overlay)

(defvar hazkey--preedit-overlay-placeholder-region nil
  "Region of the invisible placeholder character backing the preedit overlay.")
(make-variable-buffer-local 'hazkey--preedit-overlay-placeholder-region)

(defvar hazkey--candidates nil "Current candidate list (list of plists), or nil.")
(defvar hazkey--candidate-index 0 "Index of the currently highlighted candidate.")

(defun hazkey--composing-p ()
  hazkey--preedit-in-session-flag)

(defun hazkey--preedit-overlay-make-overlay (origin)
  (hazkey--preedit-overlay-delete-overlay)
  (save-excursion
    (goto-char origin)
    (hazkey--buffer-placeholder-setq hazkey--preedit-overlay-placeholder-region))
  (setq hazkey--preedit-overlay
        (make-overlay (car hazkey--preedit-overlay-placeholder-region)
                      (cdr hazkey--preedit-overlay-placeholder-region)
                      (marker-buffer origin))))

(defun hazkey--preedit-overlay-put-text (text)
  (overlay-put hazkey--preedit-overlay 'display text))

(defun hazkey--preedit-overlay-delete-overlay ()
  (when hazkey--preedit-overlay
    (delete-overlay hazkey--preedit-overlay)
    (setq hazkey--preedit-overlay nil))
  (hazkey--buffer-placeholder-delete hazkey--preedit-overlay-placeholder-region))

(defun hazkey--preedit-init ()
  (hazkey--preedit-clean-up)
  (setq hazkey--preedit-point-origin (copy-marker (point)))
  (hazkey--preedit-overlay-make-overlay hazkey--preedit-point-origin)
  (setq hazkey--preedit-in-session-flag t))

(defun hazkey--preedit-clean-up ()
  "End the current preedit session, discarding any uncommitted text."
  (hazkey--preedit-overlay-delete-overlay)
  (when hazkey--preedit-in-session-flag
    (goto-char hazkey--preedit-point-origin))
  (setq hazkey--preedit-point-origin nil
        hazkey--preedit-in-session-flag nil))

(defun hazkey--preedit-make-text (text)
  "Underline the whole preedit TEXT, mirroring `mozc-preedit-make-text'.

mozc highlights whichever character the cursor sits on; hazkey.el has
no in-preedit cursor movement (no key in `hazkey-mode-map' issues
MoveCursor), so the cursor is always at the end of the composing text
-- exactly mozc's own \"cursor == (length text)\" case, where its own
highlight-the-cursor-character step is a no-op (it tags an empty
decoration string that holds no character to tag). So there is nothing
to highlight here either: this always takes mozc's cursor-at-end path."
  (propertize text 'face 'hazkey-preedit-face))

(defun hazkey--preedit-update ()
  "Fetch the composing text and (re)draw the preedit overlay,
initializing a preedit session first if necessary.

Unlike mozc.el (whose session stays open on an empty preedit until an
explicit commit/cancel, since mozc_server itself decides whether a key
was \"consumed\"), hazkey has no such server-side signal here, so an
empty fetch ends the session outright -- matching this client's
previous behavior of falling back to ordinary `delete-backward-char'
once backspacing has cleared the whole composing text."
  (unless hazkey--preedit-in-session-flag
    (hazkey--preedit-init))
  (let ((text (or (plist-get (hazkey--req-get-composing-string) :text) "")))
    (if (string-empty-p text)
        (hazkey--preedit-clean-up)
      (hazkey--preedit-overlay-put-text nil)
      (setq hazkey--preedit-posn-origin (hazkey--posn-at-point hazkey--preedit-point-origin))
      (hazkey--preedit-overlay-put-text (hazkey--preedit-make-text text))
      ;; Cursor is always at the end of the preedit (see
      ;; `hazkey--preedit-make-text'): point always lands just past the
      ;; overlay, mirroring mozc's own cursor-at-end branch.
      (goto-char (1+ hazkey--preedit-point-origin)))))

;;;; Candidate window (overlay box, ported from mozc-cand-overlay-*)

(defvar hazkey--cand-overlay-placeholder-regions nil
  "Regions temporarily added for showing the candidate box.")
(make-variable-buffer-local 'hazkey--cand-overlay-placeholder-regions)

(defvar hazkey--cand-overlay-overlays nil "Overlays used for the candidate box.")
(make-variable-buffer-local 'hazkey--cand-overlay-overlays)

(defsubst hazkey--cand-overlay-make-overlay (beg end)
  (let ((overlay (make-overlay beg end)))
    (push overlay hazkey--cand-overlay-overlays)
    overlay))

(defsubst hazkey--cand-overlay-put-text (overlay text &optional face)
  (overlay-put overlay 'display text)
  (when face (overlay-put overlay 'face face)))

(defsubst hazkey--cand-overlay-put-space (overlay width &optional face)
  (overlay-put overlay 'display `(space . (:width (,(max 0 width)))))
  (when face (overlay-put overlay 'face face)))

(defun hazkey--cand-overlay-delete-overlays ()
  (mapc #'delete-overlay hazkey--cand-overlay-overlays)
  (setq hazkey--cand-overlay-overlays nil))

(defun hazkey--cand-overlay-clear ()
  (hazkey--cand-overlay-delete-overlays)
  (hazkey--with-buffer-modified-p-unchanged
   (hazkey--buffer-placeholder-delete-all hazkey--cand-overlay-placeholder-regions)))

(defun hazkey--cand-overlay-make-contents ()
  "Build mozc.el-style (LEFT-TEXT RIGHT-TEXT FACE) rows from hazkey's own
`hazkey--candidates'/`hazkey--candidate-index', plus a footer row
\"N/total\" like mozc's. hazkey has no annotation/shortcut/footer
protobuf fields to read, unlike `mozc-cand-overlay-make-contents' --
this is the one piece of the ported renderer rewritten rather than
transliterated, since the input data shape genuinely differs.

Unlike mozc_server (which paginates candidates server-side, a fixed
page at a time), hazkey-server's GetCandidates returns every candidate
in one response, so the windowing to `hazkey-candidates-per-page' at a
time has to happen here -- otherwise the box would try to show every
candidate at once, often wider than the window (`hazkey--cand-overlay-draw'
would then fail outright and fall back to the degraded renderer)."
  (let* ((total (length hazkey--candidates))
         (page-size hazkey-candidates-per-page)
         (page-start (* (/ hazkey--candidate-index page-size) page-size))
         (page-end (min total (+ page-start page-size))))
    (append
     (cl-loop for i from page-start below page-end
              collect (let ((c (nth i hazkey--candidates)))
                        (list (format "%d. %s" (1+ i) (plist-get c :text))
                              (plist-get c :sub-hiragana)
                              (if (= i hazkey--candidate-index)
                                  'hazkey-cand-overlay-focused-face
                                (if (= (logand i 1) 0)
                                    'hazkey-cand-overlay-odd-face
                                  'hazkey-cand-overlay-even-face)))))
     (list (list nil (format "%d/%d" (1+ hazkey--candidate-index) total)
                 'hazkey-cand-overlay-footer-face)))))

(defun hazkey--cand-overlay-estimate-width (left-text right-text space-width face
                                                        overlay posn-origin)
  (if (not (or left-text right-text))
      0
    (hazkey--cand-overlay-put-text overlay (concat left-text right-text) face)
    (let ((posn (hazkey--posn-at-point)))
      (let ((row0 (hazkey--posn-row posn-origin)) (row1 (hazkey--posn-row posn))
            (x0 (hazkey--posn-x posn-origin)) (x1 (hazkey--posn-x posn)))
        (+ (* (- row1 row0) (hazkey--window-width)) (- x1 x0)
           (if (and left-text right-text) space-width 0))))))

(defun hazkey--cand-overlay-estimate-max-width (contents &optional space-width)
  (save-excursion
    (let* ((placeholder (hazkey--buffer-insert-char))
           (overlay (make-overlay (car placeholder) (cdr placeholder))))
      (unwind-protect
          (progn
            (hazkey--cand-overlay-put-space overlay 0)
            (let ((posn-origin (hazkey--posn-at-point))
                  (space-width (or space-width (frame-char-width))))
              (apply #'max
                     (mapcar (lambda (content)
                               (hazkey--cand-overlay-estimate-width
                                (car content) (cadr content) space-width (caddr content)
                                overlay posn-origin))
                             contents))))
        (delete-overlay overlay)
        (hazkey--buffer-delete-region placeholder)))))

(defun hazkey--cand-overlay-insert-placeholder-newlines (contents-lines)
  (save-excursion
    (let ((lines-short (- contents-lines (vertical-motion contents-lines))))
      (when (> lines-short 0)
        (goto-char (point-max))
        (hazkey--buffer-placeholder-push-char
         hazkey--cand-overlay-placeholder-regions ?\n lines-short)))))

(defun hazkey--cand-overlay-draw-row (left-text right-text face x width)
  "Draw one row of the candidate box at X (pixels) spanning WIDTH pixels,
using up to 6 small overlays (left/right margin, left text, right text,
padding, and an optional wrapped-line break)."
  (let* ((x1 x) (x2 (+ x width))
         (y (or (hazkey--posn-y (hazkey--posn-at-point))
                (signal 'hazkey-draw-error (list left-text right-text))))
         (posn1 (posn-at-x-y x1 y)) (posn2 (posn-at-x-y x2 y))
         (p1 (posn-point posn1)) (p2 (posn-point posn2))
         (p1x (hazkey--posn-x (hazkey--posn-at-point p1)))
         (p2x (hazkey--posn-x (hazkey--posn-at-point p2)))
         (just-in-pos (or (= p2 (line-end-position)) (= p2x x2)))
         (p2 (if just-in-pos p2 (min (line-end-position) (1+ p2))))
         (p2x (if just-in-pos p2x (hazkey--posn-x (hazkey--posn-at-point p2))))
         (cols (- p2 p1)) (min-cols 6)
         (p2 (if (>= cols min-cols)
                 p2
               (goto-char p2)
               (hazkey--buffer-placeholder-push-char
                hazkey--cand-overlay-placeholder-regions nil (- min-cols cols))
               (+ p1 min-cols))))
    (if (or (/= (hazkey--posn-col posn1) 0)
            (progn (goto-char p1) (bolp)))
        (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 0) (+ p1 2))))
          (hazkey--cand-overlay-put-space overlay (- x1 p1x)))
      (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 0) (+ p1 1))))
        (hazkey--cand-overlay-put-text overlay "\n"))
      (goto-char (1+ p1))
      (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 1) (+ p1 2))))
        (hazkey--cand-overlay-put-space overlay (- x1 p1x))))
    (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 2) (+ p1 3))))
      (if left-text
          (hazkey--cand-overlay-put-text overlay left-text face)
        (hazkey--cand-overlay-put-space overlay 0 face)))
    (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 4) (+ p1 5))))
      (if right-text
          (hazkey--cand-overlay-put-text overlay right-text face)
        (hazkey--cand-overlay-put-space overlay 0 face)))
    (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 3) (+ p1 4))))
      (hazkey--cand-overlay-put-space overlay 0 face)
      (let ((width (- x2 (hazkey--posn-x (hazkey--posn-at-point (+ 4 p1))))))
        (hazkey--cand-overlay-put-space overlay width face)))
    (let ((overlay (hazkey--cand-overlay-make-overlay (+ p1 5) p2)))
      (hazkey--cand-overlay-put-space overlay (- p2x x2)))))

(defun hazkey--cand-overlay-draw-internal (contents x width relative-start-row
                                                      &optional max-scroll-lines)
  (let ((window-start-pos (and max-scroll-lines (window-start)))
        (scrolled-lines 0))
    (condition-case nil
        (save-excursion
          (when (>= relative-start-row 0)
            (hazkey--cand-overlay-insert-placeholder-newlines (length contents)))
          (vertical-motion relative-start-row)
          (while contents
            (while (and max-scroll-lines (< scrolled-lines max-scroll-lines)
                        (not (pos-visible-in-window-p)))
              (save-excursion (vertical-motion -1) (scroll-up 1))
              (cl-incf scrolled-lines))
            (let* ((content (car contents))
                   (left-text (car content)) (right-text (cadr content))
                   (face (caddr content)))
              (hazkey--cand-overlay-draw-row left-text right-text face x width))
            (pop contents)
            (vertical-motion 1))
          t)
      (hazkey-draw-error
       (hazkey--cand-overlay-clear)
       (when window-start-pos (set-window-start nil window-start-pos))
       nil))))

(defun hazkey--cand-overlay-draw (contents)
  "Find room near `hazkey--preedit-point-origin' and draw the candidate
box there (below, or above, or by scrolling up), signaling
`hazkey-draw-error' if there's truly no room (e.g. `truncate-lines')."
  (save-excursion
    (goto-char hazkey--preedit-point-origin)
    (let* ((contents-lines (length contents))
           (contents-width (hazkey--cand-overlay-estimate-max-width contents))
           (window-width (hazkey--window-width))
           (posn1 (hazkey--posn-at-point))
           (row0 (hazkey--posn-row hazkey--preedit-posn-origin))
           (row1 (hazkey--posn-row posn1))
           (x0 (hazkey--posn-x hazkey--preedit-posn-origin))
           (x (if (< (+ x0 contents-width) window-width)
                  x0
                (- window-width contents-width 1))))
      (if (or (>= contents-width window-width) truncate-lines)
          (signal 'hazkey-draw-error "no space to show a candidate window")
        (or (hazkey--cand-overlay-draw-internal contents x contents-width 1)
            (and (<= contents-lines row0)
                 (hazkey--cand-overlay-draw-internal
                  contents x contents-width (- 0 contents-lines (- row1 row0))))
            (hazkey--cand-overlay-draw-internal contents x contents-width 1 row0)
            (signal 'hazkey-draw-error "failed to show a candidate window"))))))

(defun hazkey--cand-fallback-string (indent-column)
  "Degraded, non-boxed candidate display used when `hazkey--cand-overlay-draw'
can't find room: one candidate per line directly below point, windowed
to `hazkey-candidates-per-page' at a time. Each line is padded with
INDENT-COLUMN spaces so the block still lines up under the preedit
instead of starting at column 0 of the next line."
  (let* ((total (length hazkey--candidates))
         (page-size hazkey-candidates-per-page)
         (page-start (* (/ hazkey--candidate-index page-size) page-size))
         (page-end (min total (+ page-start page-size)))
         (indent (make-string indent-column ?\s)))
    (concat "\n"
            (string-join
             (cl-loop for i from page-start below page-end
                      collect (let* ((c (nth i hazkey--candidates))
                                     (label (format "%d:%s" (1+ i) (plist-get c :text))))
                                (concat indent
                                        (propertize label 'face
                                                    (if (= i hazkey--candidate-index)
                                                        'hazkey-cand-overlay-focused-face
                                                      'hazkey-cand-overlay-odd-face)))))
             "\n"))))

(defvar hazkey--cand-fallback-overlay nil
  "Overlay used for the degraded fallback candidate display, if active.")

(defun hazkey--cand-fallback-clear ()
  (when (overlayp hazkey--cand-fallback-overlay)
    (delete-overlay hazkey--cand-fallback-overlay)
    (setq hazkey--cand-fallback-overlay nil)))

(defun hazkey--cand-fallback-update ()
  (hazkey--cand-fallback-clear)
  (setq hazkey--cand-fallback-overlay (make-overlay (point) (point) (current-buffer)))
  (overlay-put hazkey--cand-fallback-overlay 'before-string
               (hazkey--cand-fallback-string (current-column))))

(defun hazkey--candidates-clear ()
  "Forget the candidate list and remove any on-screen box/fallback for it."
  (setq hazkey--candidates nil hazkey--candidate-index 0)
  (hazkey--cand-overlay-clear)
  (hazkey--cand-fallback-clear))

(defun hazkey--candidates-update ()
  "(Re)draw the candidate box for `hazkey--candidates', falling back to
`hazkey--cand-fallback-update' if there's no room to draw it (mirrors
`mozc-cand-overlay-update' falling back to its echo-area renderer)."
  (hazkey--cand-overlay-clear)
  (hazkey--cand-fallback-clear)
  (let ((contents (hazkey--cand-overlay-make-contents)))
    (condition-case nil
        (hazkey--with-buffer-modified-p-unchanged
         (hazkey--cand-overlay-draw contents))
      (error
       (hazkey--cand-overlay-clear)
       (hazkey--cand-fallback-update)))))

(defun hazkey--clean-up-changes-on-buffer ()
  "Discard the preedit and candidate box, the way `hazkey-cancel' needs."
  (hazkey--preedit-clean-up)
  (hazkey--candidates-clear))

;;; Commands

(defun hazkey-input-char ()
  "Forward the character that invoked this command to hazkey-server as
romaji input."
  (interactive)
  ;; Editing the composing text invalidates any candidate list already
  ;; fetched for it, so the stale box must go before the preedit refresh
  ;; or it would keep showing alongside the updated preedit.
  (hazkey--candidates-clear)
  (hazkey--req-input-char (char-to-string last-command-event))
  (hazkey--preedit-update))

(defun hazkey-delete-backward ()
  "Delete the last composed romaji character if composing; otherwise
fall back to ordinary backward delete."
  (interactive)
  (if (hazkey--composing-p)
      (progn
        (hazkey--candidates-clear)
        (hazkey--req-delete-left)
        (hazkey--preedit-update))
    (call-interactively #'delete-backward-char)))

(defun hazkey-show-candidates ()
  "Fetch and display candidates for the current composing text, or
self-insert if nothing is being composed."
  (interactive)
  (if (not (hazkey--composing-p))
      (self-insert-command 1)
    (setq hazkey--candidates (plist-get (hazkey--req-get-candidates nil) :candidates))
    (setq hazkey--candidate-index 0)
    (hazkey--candidates-update)))

(defun hazkey-next-candidate ()
  (interactive)
  (when hazkey--candidates
    (setq hazkey--candidate-index (mod (1+ hazkey--candidate-index) (length hazkey--candidates)))
    (hazkey--candidates-update)))

(defun hazkey-previous-candidate ()
  (interactive)
  (when hazkey--candidates
    (setq hazkey--candidate-index (mod (1- hazkey--candidate-index) (length hazkey--candidates)))
    (hazkey--candidates-update)))

(defun hazkey--commit-candidate (index)
  (let ((text (plist-get (nth index hazkey--candidates) :text)))
    (hazkey--req-prefix-complete index)
    (hazkey--clean-up-changes-on-buffer)
    (insert text)
    (hazkey--req-new-composing-text)))

(defun hazkey--commit-raw-preedit ()
  (let ((text (or (plist-get (hazkey--req-get-composing-string) :text) "")))
    (hazkey--clean-up-changes-on-buffer)
    (insert text)
    (hazkey--req-new-composing-text)))

(defun hazkey-select-candidate-by-digit ()
  "Pick the Nth candidate for the digit that invoked this command, or
self-insert the digit if no candidate list is showing."
  (interactive)
  (let ((digit (- last-command-event ?0)))
    (if (and hazkey--candidates (<= 1 digit (length hazkey--candidates)))
        (hazkey--commit-candidate (1- digit))
      (self-insert-command 1))))

(defun hazkey-commit ()
  "Confirm the highlighted candidate if a candidate list is showing,
otherwise confirm the raw composing text as-is, otherwise a plain
newline."
  (interactive)
  (cond
   (hazkey--candidates (hazkey--commit-candidate hazkey--candidate-index))
   ((hazkey--composing-p) (hazkey--commit-raw-preedit))
   (t (newline))))

(defun hazkey-cancel ()
  "Abandon the current composing text and/or candidate list."
  (interactive)
  (hazkey--clean-up-changes-on-buffer)
  ;; Only reset server-side state if we're already connected: don't spawn
  ;; a server connection just to disable the mode or cancel with nothing
  ;; composed.
  (when (and hazkey--process (process-live-p hazkey--process))
    (hazkey--req-new-composing-text)))

;;; Minor mode

(defvar hazkey-mode-map
  (let ((map (make-sparse-keymap))
        ;; Digits are reserved for candidate selection, not forwarded as
        ;; romaji/symbol input (matching fcitx5-hazkey's own behavior,
        ;; which otherwise forwards every printable, unmodified ASCII
        ;; key -- including all punctuation, not just letters -- via
        ;; Key::isSimple(); see hazkey_state.cpp:26-35).
        (digits (append "0123456789" nil)))
    (cl-loop for c from ?! to ?~
             unless (memq c digits)
             do (define-key map (vector c) #'hazkey-input-char))
    (dolist (d (append "123456789" nil))
      (define-key map (vector d) #'hazkey-select-candidate-by-digit))
    (define-key map (kbd "DEL") #'hazkey-delete-backward)
    (define-key map (kbd "SPC") #'hazkey-show-candidates)
    (define-key map (kbd "TAB") #'hazkey-show-candidates)
    (define-key map (kbd "RET") #'hazkey-commit)
    (define-key map (kbd "C-g") #'hazkey-cancel)
    (define-key map (kbd "C-n") #'hazkey-next-candidate)
    (define-key map (kbd "C-p") #'hazkey-previous-candidate)
    map)
  "Keymap active while `hazkey-mode' is enabled.")

;;;###autoload
(define-minor-mode hazkey-mode
  "Toggle hazkey native input in the current buffer.

While enabled, typed romaji is forwarded to a dedicated hazkey-server
process for conversion instead of being inserted directly; see this
file's Commentary for what's in and out of scope for this v1 client."
  :lighter " 波"
  :keymap hazkey-mode-map
  (if hazkey-mode
      (hazkey--ensure-server)
    (hazkey-cancel)))

(provide 'hazkey)

;;; hazkey.el ends here
