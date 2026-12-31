# Resuming

A download writes two files beside its target `path`:

| File | Holds |
|---|---|
| `<path>.part` | the body received so far (`download.PART_SUFFIX`) |
| `<path>.part.meta` | the validator of the answer that started it, the file's size and the URL's sha256 (`download.META_SUFFIX`) |

The validator file is the deck's own JSON, `{"ifRange":"\"v1\"","total":307,"url":"<64 hex digits>"}`,
written to a temporary name and renamed, so it is never half-written. It is
written once an older part is emptied, before the first body byte, and
deleted once the file is in place.

## The validator

The validator is what `If-Range` sends back: the answer's `ETag` when it is
strong, else its `Last-Modified`. A weak ETag (`W/"..."`) cannot be used in
`If-Range` (RFC 9110, 13.1.5). An answer with neither leaves no validator
file, and its part cannot be resumed: the next call starts it over.

## The URL

Two servers can give different files the same validator, and one that ignores
`If-Range` would append its bytes to the other's. A part from another URL (a
mirror, or a new `url` for the same path) is therefore resumed only when
`sha256`, `checksumUrl` or `signatureUrl` checks the complete file; without one
it starts over. The URL counts whole: a presigned URL with a new query is
another one. It is stored as its sha256, so no token reaches the disk. A part
continued from a second URL, or whose validator file has no `url`, belongs to
none and needs a check too.

## The request

When `<path>.part` and a validator file both exist and the URL allows it, the
next request asks for the rest:

```text
Range: bytes=<size of the part>-
If-Range: <validator>
```

What the server answers decides what happens:

| Answer | Then |
|---|---|
| `206` with `Content-Range: bytes <size>-<last>/<total>` | the body is appended; `last` must be `total - 1` and `total` the size stored, else `DownloadError` reason `"range"` |
| `206` with `Content-Range: bytes <size>-<last>/*` | as above with `total` the size stored; with no size stored (the first answer had no `Content-Length`) the end cannot be told: `"range"` |
| `200` | the server ignored the range, or the validator no longer matches (the file changed): the part is written over from byte 0 and the new validator stored |
| `416` with `Content-Range: bytes */<size>` | the part was already complete; it is checked and renamed |
| `416` otherwise | the part and validator are deleted and the file fetched again |
| `206` to a request without `Range` | `DownloadError` reason `"range"` |

A `206` whose `Content-Range` does not start at the part's size, names
several ranges, or whose body is shorter or longer than the range is a
server fault, not a reason to guess: it fails, and the part is cut back to
its size before the request, which the error's `offset` holds. A `206` body
is checked against its range even when it is chunked; no byte past the range
is written.

A server that sent no `Content-Length` on the first answer and resumes with
a `*` size fails every resume this way, and the part is kept each time: the
deck does not restart on its own. `download.discard(path)` drops the part,
and the next call fetches the file from byte 0.

## An answer without a length

An answer with neither `Content-Length` nor chunking ends when the connection
closes, so a connection lost mid-body cannot be told from the end, and the
short file is renamed into place. A server that announces no length cannot be
checked for completeness: give `sha256` or `checksumUrl`.

## Within one call

A transient failure mid-body (`"closed"`, `"timeout"`, a reset) leaves the
bytes received in the part file, and the retry resumes from there. With
`maxRetries` 3, a download over a link that drops every few megabytes still
completes, each request asking only for the rest.

## Across calls

Any failure but a failed check leaves the part file, so calling
`download` again resumes it:

```jennifer
import "@skiffyard/download/" as download;

def o as download.Options init download.Options{};
def done as bool init false;
while (not $done) {
    try {
        download.download($url, "big.iso", $o);
        $done = true;
    } catch (e) {
        if ($e.kind != "timeout" and $e.kind != "closed" and $e.kind != "net") {
            throw $e;
        }
    }
}
```

`download.discard(path)` deletes the part and validator files, so the next
call starts from zero; the target itself is left alone.

## Mismatches

A part file that fails its sha256 or signature check is deleted together
with its validator file: resuming a corrupt part would only append to it.
The target `path` is not touched. Nothing is quarantined; the
`DownloadError` (reason `"checksum"` or `"signature"`) carries the size of
the deleted part in `offset`, and the computed digest in its message.

A validator file that is not the deck's JSON is not repaired either:
`DownloadError` reason `"state"`, naming the file. Delete it (or call
`discard`) to start over.
