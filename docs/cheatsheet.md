<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# download cheatsheet

Every export of `@skiffyard/download`. Guides are listed in
[the introduction](index.md).

```jennifer
import "@skiffyard/download/" as download;
```

A download throws a `DownloadError` (kind `"download"`, see its `reason`)
for the deck's own failures; `"limit"`, `"timeout"`, `"closed"`,
`"cancelled"`, `net.NetError` (kind `"net"`), the `http` module's `"http"`
and `fs` errors pass on unchanged.

## Constants

| Constant | Value | Meaning |
|---|---|---|
| `ERROR_KIND` | `"download"` | the `kind` of every error the deck throws itself |
| `DEFAULT_MAX_BYTES` | `1073741824` | the size cap a `maxBytes` of 0 stands for (1 GiB) |
| `CHECKSUM_MAX_BYTES` | `1048576` | the most a checksum file may hold (1 MiB) |
| `SIGNATURE_MAX_BYTES` | `16384` | the most a signature file may hold (16 KiB) |
| `SIGNED_MAX_BYTES` | `268435456` | the largest file a whole-file signature is checked on (256 MiB) |
| `PART_SUFFIX` | `".part"` | the part file is `<path>.part` |
| `META_SUFFIX` | `".part.meta"` | its validator file is `<path>.part.meta` |

## Types

A literal of a deck struct names every field, so build `Options` from
`download.defaultOptions()` or the zero value (`def o as download.Options;`)
and set fields.

### `Options`

| Field | Meaning |
|---|---|
| `mirrors as list of string` | further URLs of the same file, tried in order |
| `headers as map of string to string` | request headers, not `Range` / `If-Range`; dropped on a cross-origin redirect |
| `sha256 as string` | the expected sha256 in hex; `""` for none |
| `checksumUrl as string` | a `SHA256SUMS` / `*.sha256` file to read the sha256 from; `""` for none |
| `checksumName as string` | its entry to use; `""` for the URL's last path segment |
| `signatureUrl as string` | a detached Ed25519 signature (raw, signify, minisign); over the checksum file when there is one, else over the file |
| `publicKey as string` | the key for it: a signify / minisign key file or key line, or 64 hex digits |
| `maxBytes as int` | the largest file; 0 = `DEFAULT_MAX_BYTES`, `math.MAX_INT` = none |
| `timeoutMs as int` | connect and idle timeout per read; 0 = 30 s |
| `maxRedirects as int` | 3xx hops per request; 0 = none |
| `maxRetries as int` | retries per URL after a transient failure; 0 = none |
| `backoffMs as int` | first pause before a retry, doubled per retry, at most 30 s; 0 = 250 |
| `tlsOptions as net.TLSOptions` | TLS for `https://` (`caCert`, ...) |
| `progress as func` | called with a `Progress` after each piece written; unset for none |

### `Progress`

| Field | Meaning |
|---|---|
| `url as string` | the URL being fetched, as given |
| `received as int` | bytes in the part file so far |
| `total as int` | the file's size; -1 when the server does not say |
| `attempt as int` | the attempt at this URL, from 1 |

### `Result`

| Field | Meaning |
|---|---|
| `path as string` | the file written |
| `url as string` | the URL that served it, as given |
| `bytes as int` | its size |
| `sha256 as string` | its sha256, lowercase hex |
| `resumed as bool` | a part file from before was continued |
| `attempts as int` | requests made at the URL that served it |

### `DownloadError`

Every error of kind `"download"`.

| Field | Meaning |
|---|---|
| `kind as string` | always `"download"` |
| `message as string` | `download: <what went wrong>`; never a URL's query or credentials |
| `reason as string` | `"input"`, `"status"`, `"range"`, `"redirect"`, `"checksum"`, `"checksum-file"`, `"signature"` or `"state"` |
| `url as string` | the URL concerned, without user info, query or fragment; `""` for none |
| `status as int` | the HTTP status for `"status"`, `"redirect"` and `"range"` (206), else 0 |
| `offset as int` | bytes in the part file when it failed |

## Downloading

| Function | Returns | Does |
|---|---|---|
| `download.download(url, path)` | `Result` | `downloadWith` with `defaultOptions()` |
| `download.downloadWith(url, path, options)` | `Result` | download into `<path>.part`, resume, retry, try mirrors, check, rename to `path` |
| `download.defaultOptions()` | `Options` | 5 redirects, 3 retries, 500 ms first backoff |
| `download.discard(path)` | `null` | delete the part and validator files of `path` |

## Checking

| Function | Returns | Does |
|---|---|---|
| `download.checksumFor(text, name)` | `string` | the sha256 a `SHA256SUMS` / `*.sha256` text gives for `name` (strict) |
| `download.verifySignature(message, signature, publicKey)` | `bool` | whether a raw, signify or minisign Ed25519 signature over `message` verifies |
| `download.fileSha256(path)` | `string` | a file's sha256, read a piece at a time |
