# Errors

The deck's own failures are one struct, `download.DownloadError`, kind
`"download"` (`download.ERROR_KIND`). Read its fields once the kind matches:

```jennifer
use io;
import "@skiffyard/download/" as download;

try {
    download.download($url, "app.tar.gz");
} catch (e) {
    if ($e.kind == download.ERROR_KIND) {
        def de as download.DownloadError init $e;
        io.eprintf("%s (%s, HTTP %d)\n", $de.message, $de.reason, $de.status);
    }
    throw $e;
}
```

| `reason` | When | Part file |
|---|---|---|
| `"input"` | the caller's arguments: a URL that is not `http(s)://` with a host, a malformed URL (an unclosed `[`, a port that is not a number up to 65535), a negative number, a `Range` / `If-Range` header, a sha256 that is not 64 hex digits, a malformed public key, `signatureUrl` without `publicKey` (or the reverse), `checksumName` without `checksumUrl`, a URL without a file name to look up or whose file name is not valid percent-encoding; nothing is sent | untouched |
| `"status"` | a final answer that is not `200` / `206` (after retries for 408, 429, 5xx); `status` holds it | kept |
| `"range"` | a `206` to a request without `Range`, a `Content-Range` that does not answer the range asked (with a `*` size: one that does not end at the size stored, or no size stored), a size that changed under the same validator, a `206` body shorter or longer than its range | kept, as it was before the request |
| `"redirect"` | more than `maxRedirects` hops, a 3xx without `Location` or with a malformed one, a hop to a scheme other than http(s), from `https` to `http` | kept |
| `"checksum"` | the file's sha256 differs from the expected one, or `sha256` differs from the checksum file's entry | deleted |
| `"checksum-file"` | a malformed checksum file, not UTF-8, no entry for the name, two different digests for it | untouched |
| `"signature"` | a malformed signature, or one that does not verify (over the checksum file or the file) | deleted when over the file |
| `"state"` | `<path>.part.meta` is not the deck's validator file | untouched |

`url` is the URL concerned without user info, query or fragment, and the
message never quotes a URL: a presigned URL's signature or a token in the
query stays out of logs. `offset` is the part file's size when it failed.
`status` is the HTTP status of the answer that failed for `"status"`,
`"redirect"` and `"range"` (always `206`), else 0.

A body that ends early is `"closed"` only when the answer said how long it is
(`Content-Length`, chunking). Without that the end of the connection is the end of
the body, and a cut one looks complete: give `sha256` or `checksumUrl` to have it
checked.

## Generic kinds

These pass through unchanged, never wrapped in a `DownloadError`:

| Kind | From | Retried |
|---|---|---|
| `"net"` | `net.NetError`: refused, reset, DNS, TLS, closed before the answer | yes, but TLS |
| `"timeout"` | the connect or a read past `timeoutMs` | yes |
| `"closed"` | the body cut short | yes, resuming |
| `"limit"` | a size cap, below | no |
| `"cancelled"` | `task.cancel` of the downloading task | no |
| `"http"` | the `http` module: a malformed answer (bad status line, headers, chunking) | no; next mirror |

A retried kind that still fails after `maxRetries` moves to the next mirror;
the last mirror's error is thrown. `fs` errors (a missing directory, a full
disk, no permission) pass on as the `fs` library throws them. A throw from
the `progress` callback reaches the caller unchanged whatever its kind: it is
neither retried nor handed to the next mirror.

## Caps

| Cap | Size | Kind |
|---|---|---|
| the file | `maxBytes`, 1 GiB by default (`DEFAULT_MAX_BYTES`); checked against `Content-Length` before the body, against `Content-Range`, and as the body arrives | `"limit"` |
| a checksum file | 1 MiB (`CHECKSUM_MAX_BYTES`) | `"limit"` |
| a signature file | 16 KiB (`SIGNATURE_MAX_BYTES`) | `"limit"` |
| a file checked by a whole-file signature | 256 MiB (`SIGNED_MAX_BYTES`), checked like `maxBytes` when that is higher | `"limit"` |
| response head, chunk framing | the `http` module's | `"limit"` |

A cap reached before the body leaves no part file; one reached mid-body
keeps the bytes under the cap. Raising `maxBytes` and calling again resumes.
Under a whole-file signature's cap the part is deleted: it could never be
checked.
