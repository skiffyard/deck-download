<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Verifying

Every download's sha256 is computed (`Result.sha256`). The options add
checks; all of them run on the complete part file before it is renamed, and
a part that fails is deleted.

| Option | Check |
|---|---|
| `sha256` | the file's sha256 equals this hex digest (either case) |
| `checksumUrl` | the file's sha256 equals its entry in this checksum file |
| `signatureUrl` + `publicKey` | an Ed25519 signature over the checksum file, or over the file when there is no checksum file |

The checksum file and the signature are fetched first (same headers,
timeouts, redirects and retries, no mirrors), so a missing entry or a bad
signature fails before the download starts.

## Checksum files

```jennifer
import "@skiffyard/download/" as download;

def o as download.Options init download.defaultOptions();
$o.checksumUrl = "https://example.com/releases/1.2.0/SHA256SUMS";
download.downloadWith("https://example.com/releases/1.2.0/app.tar.gz", "app.tar.gz", $o);
```

The entry looked up is `checksumName`, or the last path segment of the URL
(percent-decoded): `app.tar.gz` above. A file name differing from the URL's
(a mirror's `?download` URL) needs `checksumName`. Given both `sha256` and
`checksumUrl`, they must agree.

The file is read strictly, at most 1 MiB (`CHECKSUM_MAX_BYTES`):

| Line | Form |
|---|---|
| `<64 hex>  <name>` | GNU `sha256sum` (text mode) |
| `<64 hex> *<name>` | GNU `sha256sum -b` (binary mode) |
| `\<64 hex>  <escaped name>` | GNU for a name with `\` or a line break (`\\`, `\n`) |
| `SHA256 (<name>) = <64 hex>` | BSD tagged (`sha256sum --tag`, OpenBSD `sha256`) |
| `<TAG> (<name>) = <hex>` | another algorithm's tagged line: skipped |
| `<64 hex>` alone | a `*.sha256` file holding only the digest: used for any name |

A name matches as written or with a leading `./`. LF or CRLF line ends;
a blank line, a comment, a short digest or two different digests for the
name are `DownloadError` reason `"checksum-file"`, as is a file without the
name. `download.checksumFor(text, name)` is the same parser for a file
already at hand.

## Signatures

`publicKey` is one of:

- a signify or minisign public key file (`untrusted comment: ...` and the
  key line), or the key line alone (`RWQ...`: `Ed`, an 8-byte key id, the
  32-byte key, base64);
- 64 hex digits: a bare Ed25519 public key.

The signature at `signatureUrl` (at most 16 KiB) is one of:

| Form | Layout | Signed message |
|---|---|---|
| raw | 64 bytes, or one line of their base64 | the message |
| signify | `untrusted comment:` line, base64 of `Ed` + key id + signature | the message |
| minisign legacy | as signify, then `trusted comment:` and its base64 global signature | the message |
| minisign prehashed | the same with algorithm `ED` (current minisign's default) | the BLAKE2b-512 of the message |

For minisign the global signature, over the signature and the trusted
comment, must verify too, so an edited trusted comment fails. When key and
signature both carry a key id they must match. signify's embedded form
(`signify -S -e`, OpenBSD's `SHA256.sig`) and minisign's encrypted secret
keys are not read; only public keys and detached signatures are.

```jennifer
use fs;
import "@skiffyard/download/" as download;

def o as download.Options init download.defaultOptions();
$o.checksumUrl = "https://example.com/releases/1.2.0/SHA256SUMS";
$o.signatureUrl = "https://example.com/releases/1.2.0/SHA256SUMS.minisig";
$o.publicKey = fs.readString("release.pub");     # the project's minisign key
download.downloadWith("https://example.com/releases/1.2.0/app.tar.gz", "app.tar.gz", $o);
```

Signing the checksum file is the cheap way: it is small, and the file is
then checked by its sha256. A signature over the file itself is checked on
the part file: a prehashed minisign signature is hashed a piece at a time,
the other forms need the whole file in memory and are refused (`"limit"`)
above 256 MiB (`SIGNED_MAX_BYTES`).

`download.verifySignature(message, signature, publicKey)` checks a signature
over bytes in memory and returns whether it verifies; a malformed signature
or key throws.

## A file already on disk

```jennifer
use fs;
use io;
import "@skiffyard/download/" as download;

def sums as string init fs.readString("SHA256SUMS");
if (download.fileSha256("app.tar.gz") != download.checksumFor($sums, "app.tar.gz")) {
    io.eprintf("app.tar.gz does not match SHA256SUMS\n");
}
```
