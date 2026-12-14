<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Downloading

`download.download(url, path)` fetches `url` into `path` with
`download.defaultOptions()`. `download.downloadWith(url, path, options)`
takes the options:

```jennifer
use io;
use math;
import "@skiffyard/download/" as download;

def o as download.Options init download.defaultOptions();
$o.maxBytes = math.MAX_INT;        # an ISO image: no size cap
$o.timeoutMs = 60000;              # a minute without a byte is a stall
$o.headers = {"Authorization": "Bearer " + $token};
def r as download.Result init download.downloadWith($url, "disk.iso", $o);
io.printf("%s from %s\n", $r.path, $r.url);
```

The body goes into `<path>.part` as it arrives. When it is complete and
checked, the part file is synced, renamed to `path` (replacing a file there)
and the directory synced, so `path` is either the old file or the whole new
one, never a partial file. The `Result` gives the size, the sha256 (always
computed), the URL that served it, and whether a part from before was
continued.

## Options

The zero `Options` (`def o as download.Options;`) works: 1 GiB cap, 30 s
idle timeout, no redirects, no retries, no checks. `defaultOptions()` turns
on 5 redirects and 3 retries with a 500 ms first backoff.

| Field | Zero value | Notes |
|---|---|---|
| `maxBytes` | 1 GiB | `math.MAX_INT` lifts it; checked against `Content-Length` before the body, and as it arrives |
| `timeoutMs` | 30 s | connect deadline and idle timeout per read (the `http` module's) |
| `maxRedirects` | 0 | 3xx hops per request |
| `maxRetries` | 0 | retries per URL |
| `backoffMs` | 250 | first pause, doubled per retry, at most 30 s |
| `headers` | none | sent with every request; `Range` and `If-Range` are the deck's |
| `tlsOptions` | system roots | a `net.TLSOptions`, e.g. `caCert` for a private CA |

A negative number, a URL that is not `http://` or `https://` or is
malformed, a `Range` header or a malformed sha256 is refused before anything
is sent
(`DownloadError` reason `"input"`).

## Redirects

`http.openStream` follows no redirects, so the deck follows them itself, up
to `maxRedirects` per request: `301`, `302`, `303`, `307` and `308` with a
`Location`, resolved against the URL that answered. A hop from `https` to
`http` is refused, as is one to any other scheme. A hop to another origin
(scheme, host, port) drops the caller's `headers`, so a token meant for one
host does not reach the next; `Range` and `If-Range` go along. A release
host that redirects to a storage host therefore gets the token on the first
request only.

## Retries

A transient failure is retried up to `maxRetries` times at the same URL:

| Failure | Transient |
|---|---|
| `net.NetError` (refused, reset, DNS, closed before the answer) | yes, but not reason `"tls"` |
| `"timeout"` (connect or a read) | yes |
| `"closed"` (the body cut short) | yes; the retry resumes where the part ends |
| HTTP 408, 429, 5xx | yes; a `Retry-After` in seconds raises the pause (at most 30 s) |
| any other status, a bad `Content-Range`, a bad redirect | no |
| `"limit"`, `"cancelled"`, `fs` errors | no, and no mirror either |

The pause before retry `n` (from 0) is `backoffMs * 2^n`, at most 30 s. A
GET is safe to repeat, and with a validator each retry asks only for the
bytes still missing.

## Mirrors

`mirrors` lists further URLs of the same file. When a URL fails after its
retries, or answers a status that is not retried (a 404), or serves a file
that fails its check, the next one is tried; the error of the last one is
thrown. The part file carries over: a mirror that has the same validator
(the same `Last-Modified`, say) continues it, any other starts it over.

```jennifer
import "@skiffyard/download/" as download;

def o as download.Options init download.defaultOptions();
$o.mirrors = ["https://mirror-a.example.org/app.tar.gz", "https://mirror-b.example.net/app.tar.gz"];
$o.sha256 = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
download.downloadWith("https://example.com/app.tar.gz", "app.tar.gz", $o);
```

## Progress

Jennifer has no closures, so progress is a named function in `progress`,
called with a `download.Progress` after each piece written (at most 64 KiB):

```jennifer
use io;
import "@skiffyard/download/" as download;

func show(p as download.Progress) {
    io.eprintf("\r%d / %d bytes (attempt %d)", $p.received, $p.total, $p.attempt);
}

def o as download.Options init download.defaultOptions();
$o.progress = show;
download.downloadWith($url, "app.tar.gz", $o);
```

`total` is -1 when the server sends no length. A throw from the callback
stops the download; it reaches the caller unchanged whatever its kind (a
`"timeout"` from it is not retried, a `"net"` not handed to a mirror), and
the part file stays for the next call to resume. `task.cancel` on the downloading task does the
same with kind `"cancelled"`.

One download per path at a time: two calls on the same path share its part
file.
