# @skiffyard/download

Downloads an `http://` or `https://` URL to a file, the way a release
installer or a mirror script needs it: the body is streamed into
`<path>.part`, an interrupted download is resumed with `Range` and
`If-Range`, transient failures are retried with backoff, mirrors are tried in
order, and the finished file is checked (a sha256, a `SHA256SUMS` file, an
Ed25519 signature in raw, signify or minisign form) before it is renamed into
place. Built on the bundled `http` module's `openStream`, so memory use does
not grow with the file.

```jennifer
use io;
import "@skiffyard/download/" as download;

def o as download.Options init download.Options{
    checksumUrl: "https://example.com/releases/1.2.0/SHA256SUMS"
};
def r as download.Result init download.download(
    "https://example.com/releases/1.2.0/app.tar.gz", "app.tar.gz", $o);
io.printf("%d bytes, sha256 %s\n", $r.bytes, $r.sha256);
```

## Conventions

Snippets import the deck as `download` and build `Options` with a
literal naming the fields that differ from the defaults. Calling
`download` again after a failure resumes where the part file ends.

## Guides

| Page | What it covers |
|---|---|
| [Downloading](downloading.md) | URLs, options, mirrors, redirects, retries, progress |
| [Resuming](resuming.md) | the part and validator files, `Range` / `If-Range`, when a part starts over |
| [Verifying](verifying.md) | sha256, checksum files, signatures (raw, signify, minisign) |
| [Errors](errors.md) | `DownloadError` and its reasons, the generic kinds, caps |

## Requirements

Jennifer 0.31.0 or newer, the default `jennifer` binary
(not `jennifer-tiny`: no `net`), and the `net` capability. Add it with:

```sh
jvc add @skiffyard/download
```

BitTorrent web seeds (BEP 19) are planned for a later version.
