# Design

## Scope

One URL (with mirrors of it) to one file, over the bundled `http` module:
streaming, resuming, retries, redirects, and checks by sha256, checksum file
and Ed25519 signature. Out of scope for 0.1.0: several files at once,
parallel ranges of one file, BitTorrent web seeds (BEP 19, planned), other
digests than sha256 (`SHA512SUMS`), OpenPGP signatures, signify's embedded
signatures, and any lock against two processes downloading to one path.

## Decisions

- **Streamed into a part file.** `http.openStream` hands the body over in
  pieces of at most 64 KiB, each written to `<path>.part` at once, so a
  4 GiB image needs no more memory than a small file. The part is synced,
  renamed over `path` and the directory synced: `path` never holds a partial
  or unchecked file.
- **The validator beside the part.** The `If-Range` value (strong ETag, else
  Last-Modified) and the size are kept in `<path>.part.meta`, written by
  write-and-rename before the first body byte, after an older part is emptied:
  a new validator beside old bytes would resume the wrong file. A part without
  one is not resumed: without `If-Range`, a server whose file changed would append new bytes to
  old ones. A weak ETag is not a valid `If-Range` value.
- **The part belongs to its URL.** The validator file holds the sha256 of the
  URL (not the URL, which may carry a token). Without a check of the complete
  file, a part from another URL starts over: a mirror that honours `Range` but
  ignores `If-Range` would otherwise have its half joined to another file's.
- **The server decides.** Resuming sends `Range` and `If-Range` and follows
  the answer: `206` appends, `200` starts over (no second request), `416`
  with the part's size finishes. The deck never compares validators itself.
- **Strict ranges.** A `206` must answer the range asked, from the part's
  size to the end, with the size stored; its body must fill the range. A
  mismatch is a server fault and fails (reason `"range"`) instead of
  restarting, so a broken server is noticed rather than downloaded from
  forever.
- **Hash after, not during.** The sha256 is computed over the finished part
  file. A resumed part would need its old bytes hashed anyway, and one pass
  over the file keeps the code path the same for every case.
- **Delete on mismatch.** A part that fails its check is deleted with its
  validator file, not quarantined: resuming it would append to bad bytes,
  and a quarantine directory would grow without bound. The error says which
  digest was found. With mirrors, the next one is tried from zero.
- **Redirects in the deck.** `openStream` follows none. The deck follows up
  to `maxRedirects`, refuses `https` to `http` and non-http schemes, and drops
  the caller's headers on a cross-origin hop, as `http.send` does. The same
  rule covers mirrors, the checksum file and the signature: `headers` go only
  to the origin of the download's own URL.
- **Retries.** A GET is safe to repeat, so transport failures, timeouts, a
  cut body and 408 / 429 / 5xx are retried, each attempt resuming. A TLS
  failure, a cap, a cancel, a malformed answer and 4xx are not. Backoff
  doubles from `backoffMs`, raised to a `Retry-After` in seconds, capped at
  30 s.
- **Progress as a function value.** A function in `Options.progress` gets a
  `Progress` per piece. A throw from it stops the download and keeps the part,
  which doubles as a cancel. It passes on unchanged, never retried or sent to a mirror: `report` puts a value in a
  `channel` made per call before it passes the throw on, and the retry and
  mirror loops rethrow while that channel holds one (a module keeps no
  mutable state).
- **Checks first.** The checksum file and signature are fetched and verified
  before the download, so a wrong key, a missing entry or a malformed file
  costs no bandwidth.
- **Signature formats.** Ed25519 only: raw 64 bytes (or their base64 line),
  signify detached, minisign legacy (`Ed`) and prehashed (`ED`), with the
  minisign global signature over the trusted comment. Key ids are compared
  when both sides have one. One signature option applies to the checksum
  file when there is one, else to the file: that is how release pages pair
  them (`SHA256SUMS` + `SHA256SUMS.minisig`, or `app.tar.gz.minisig`).

## Errors

`DownloadError` (kind `"download"`) with `reason` `"input"`, `"status"`,
`"range"`, `"redirect"`, `"checksum"`, `"checksum-file"`, `"signature"`,
`"state"`, and `url`, `status`, `offset`. `"limit"`, `"timeout"`,
`"closed"`, `"cancelled"`, `"net"` and the `http` module's `"http"` pass on
unchanged. The deck's own caps throw `"limit"`. Messages and `url` never
carry a query, fragment or user info.

## Security and limits

- The file is capped by `maxBytes` (1 GiB unless set), the checksum file at
  1 MiB, the signature at 16 KiB, a whole-file signature check at 256 MiB;
  the `http` module caps the head and chunk framing. Every read has the idle
  timeout.
- Caller input is checked before anything is sent.
- Credentials: `headers` stay on the origin they were given for. Nothing from
  a URL's query or user info reaches an error.
- Hostile servers: a wrong `Content-Range`, a short or long `206` body, a
  size change under one validator, an endless body and a redirect loop all
  end in an error, never in a file that looks complete.

## Testing and validation

The overlay runs a fake server on a loopback port: a raw TCP listener
scripted per connection (status, headers, a body cut short, a close without
an answer, no answer at all), which records the request heads, so the tests
check `Range` and `If-Range` as sent. One test resumes against
`httpd.serveFile` with ETags on (Go's `net/http` range handling). The
signature fixtures are generated by `testdata/gen/signatures.j` with the
`crypto` library in the signify and minisign layouts; the minisign code was
also checked by hand against real signatures (minisign 0.12's release, both
`Ed` and `ED`), not part of the suite since it needs the network.

Not covered by tests: TLS (no certificate fixture; the `http` module's TLS
is tested upstream), a TLS failure not being retried, and cancellation.

## Known limitations and open questions

- A body whose end is the end of the connection (no `Content-Length`, no
  chunking) cannot be told from a cut one; only a check notices.
- One download per path at a time; nothing locks the part file.
- `Retry-After` as an HTTP date is ignored (the backoff applies).
- A server sending `Content-Encoding` is saved as sent; the deck asks for no
  encoding.
- signify's embedded signatures (`SHA256.sig`) would need the signed text
  split from the signature; a later version may read them.
- BitTorrent web seeds (BEP 19): a `.torrent`'s `url-list` as mirrors with
  the piece hashes as checks.

## Dependencies on the interpreter

`>=0.31.0`: the optional `opts? as Options` with its field defaults. Also
used: `http.openStream`, `fs.sync`, `fs.syncDir`, `fs.rename`, `hash.stream`
(`sha256`, `blake2b-512`), `crypto.verify("ed25519", ...)`, `uri.resolve`.
`net` makes it a default-binary deck: `jennifer-tiny` has no network.
