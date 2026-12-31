# LoKoKeyboard pairing protocol, version 1

How the LoKoKeyboard app and `lokokeyboard.koplugin` pair once, then send text
only between paired devices. The plugin is standalone: it does not use or
change localsend.koplugin or any other plugin.

## Identities

- **Reader:** on first use, the plugin generates an ECDSA P-384 (secp384r1)
  key and a self-signed certificate signed with SHA-384 (LuaJIT FFI to the
  libcrypto KOReader bundles) and stores them in `<settings>/lokokeyboard/`.
  The plugin reuses this identity across restarts so the phone can recognize
  the reader. The certificate authenticates the reader. TLS negotiates the
  key exchange separately.
- **Phone:** the app's existing per-install TLS certificate (RSA-2048,
  self-signed).
- A fingerprint is the SHA-256 of a certificate's DER encoding, written as
  lowercase hex: `kfp` for the reader and `pfp` for the phone. Both sides
  compute it from the DER and never take it from the peer's claim.

## Transport

- TCP port 53319, separate from LocalSend (53317) and the app's own server
  (53318). TLS 1.2 or later only.
- The reader requires a client certificate and ends the handshake without one.
  It skips chain validation and authorizes the exact `pfp` before reading any
  request byte, on every connection, resumed sessions included. A phone that
  isn't paired is closed unread unless a pairing session is waiting for its
  first request.
- The phone trusts no CA (`SecurityContext(withTrustedRoots: false)`). It
  accepts the server only if `sha256(DER) == kfp`, and checks the peer
  certificate again after the handshake, before writing anything.
- Framing: each exchange is one JSON request line and one JSON reply line.
  Reads are bounded (4 KiB per read, 64 KiB per request), and anything after
  the newline is dropped. The handshake must finish within 3 s and each
  request within 5 s. At most 3 connections are open at once.
- All socket work is non-blocking and runs from short UI-loop ticks, so a
  stalled or hostile peer cannot freeze KOReader.

## Pairing

1. **Pair a phone** on the reader generates a 16-byte `token` and shows a QR
   code:
   `lokokb://pair?v=1&h=<IPv4>&p=53319&t=<b64url token>&f=<b64url kfp bytes>&n=<percent-encoded reader name>`.
   The token works once and expires after 2 minutes.
2. The phone connects, pins `kfp` from the QR code, and sends
   `{"op":"pair","token":…,"nonce":<b64url 16 random bytes>,"name":"Pixel 8"}`.
3. The reader compares the token in constant time. The first valid use spends
   the token, whatever happens after; 5 wrong tokens end the session. A
   pending approval then starts, bound to this connection and this `pfp`.
4. Both sides compute
   `code = HMAC-SHA256(token, "lokokb-pair-v1" ‖ nonce ‖ kfp ‖ pfp)`, take the
   first 4 bytes as a big-endian integer and use that value mod 10^6 as 6
   digits, with `kfp` and `pfp` as raw 32-byte digests. The nonce comes from
   the phone and never appears in the QR code, so someone who only saw the
   code cannot precompute or grind a matching number. The reader shows
   "Pair with Pixel 8?", the number, and Deny/Allow; the phone shows the same
   number and has no button. Different numbers mean Deny.
5. **Allow:** the reader replies `{"ok":true,"name":…,"secret":<b64url 32
   bytes>}` on the same connection and waits for `{"op":"confirm"}`. It stores
   the phone (`pfp`, name, secret) only when the confirm arrives, then replies
   `{"ok":true}`. The phone stores the reader (`kfp`, name, address, secret)
   only after that final `ok`.
6. **Deny**, closing the page or 2 minutes without a decision reply
   `{"ok":false,"error":"denied"}`. If the phone disconnects while the
   approval is pending, it is cancelled. If the phone disconnects after Allow
   but before its confirm, nothing is stored and the reader says pairing
   didn't finish.

## Requests from a paired phone

| Request | Reply |
| --- | --- |
| `{"op":"hello"}` | `{"ok":true,"name":…,"field":bool}`. `field` says only whether text could be inserted now. |
| `{"op":"text","text":…[,"session":…]}` | `{"ok":true,"session":…}`, or `error` `no_field`, `field_changed`, `too_long` or `bad_request` |
| `{"op":"unpair"}` | `{"ok":true}`: the reader forgets this phone |

Requests from a phone that isn't paired get `not_paired`.

**Text** is inserted at the cursor of the focused field and is never treated
as a key press: a newline is inserted as a character and never submits a
dialog. Focus is checked at the moment of insertion, and nothing is queued. A
field counts only if it is in the topmost dialog that has a field, is
editable and focused, and is not a password field.

- At most 4 KiB of UTF-8 per request. The phone splits longer text on
  character boundaries.
- The reply carries the field's focus-session id. Each later chunk names it,
  and the reader refuses a chunk with `field_changed` once that field lost
  focus, another field took it, or the dialog closed.
- The phone treats `no_field` and `field_changed` as the end of that send. It
  reports how much was delivered and never resends on its own.

## When the receiver runs

- While the pairing page shows a live code, a pending approval or an
  unconfirmed Allow.
- While at least one phone is paired and a qualifying text field is open.
- Otherwise it is stopped: with no phone paired, opening a field starts nothing
  and shows nothing. When it is no longer needed, it finishes writing replies
  already being sent without accepting new connections, then stops.

## Revocation

- **On the reader:** Remove deletes the phone's `pfp` and secret and closes its
  open connections. Later connections from it are closed unread.
- **From the phone:** `unpair` deletes the phone on the reader. If the reader
  can't be reached, the app forgets the reader locally and says that the
  reader still lists the phone until it is removed there.

## Finding the reader after its address changes

The reader broadcasts nothing. When the saved address fails, the phone sends a
UDP probe to the broadcast address on port 53319:
`{"lokokb":1,"c":<b64url 16 random bytes>,"p":<b64url HMAC(secret,"lokokb-probe-v1"‖c)[0..16]>}`.
The reader answers by unicast with
`{"lokokb":1,"r":<b64url HMAC(secret,"lokokb-answer-v1"‖c)[0..16]>}` only when
`p` matches a currently paired phone's secret, and only while its receiver
runs. Anyone else, including revoked phones, gets no answer.

- The phone accepts only an answer to its current, outstanding challenge, and
  only for a short time.
- An answer is only a hint. The phone saves the new address only after a
  pinned mutual-TLS connection to it succeeds.
- The reader ignores a challenge it has seen in the last 10 minutes. This only
  suppresses duplicates while entries are kept; it is not replay protection.

This hides which reader answers from anyone without a secret, but not that
something is there: while a field is open, the TCP listener on 53319 is
visible to a port scan.

## Storage and logging

- On a Kindle, `<settings>` is on the user-visible FAT partition, where file
  permissions don't apply. Anyone with the device or its USB storage can read
  the reader's key and the per-pair secrets.
- Tokens, codes, secrets, typed text and private keys are never logged.

## Limits

- IPv4 only. On a network without IPv4, the reader asks you to connect to
  Wi-Fi.
- One request per exchange: the phone waits for each reply before it sends
  anything else.
