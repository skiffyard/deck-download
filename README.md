# @skiffyard/download

[![test](https://github.com/skiffyard/deck-download/actions/workflows/test.yml/badge.svg)](https://github.com/skiffyard/deck-download/actions/workflows/test.yml)
[![Documentation](https://img.shields.io/badge/docs-github%20pages-blue)](https://skiffyard.github.io/deck-download/)
[![release](https://img.shields.io/github/v/release/skiffyard/deck-download)](https://github.com/skiffyard/deck-download/releases/latest)

HTTP(S) downloads to a file for a [Jennifer](https://jennifer-lang.dev/)
program: the body streamed into `<path>.part`, resumed with `Range` and
`If-Range` after an interruption, transient failures retried with backoff,
mirrors tried in order, and the file checked against a sha256, a
`SHA256SUMS` file or an Ed25519 signature (raw, signify, minisign) before it
is renamed into place.

**[Documentation](https://skiffyard.github.io/deck-download/)**

## Install

```sh
jvc add @skiffyard/download
```

This vendors the deck to `vendor/<scope>/download/`. Without `jvc`, unpack the
`src/` subtree of a release archive (`<scope>-download-<version>.tar.gz`) there.

## Usage

```jennifer
use io;
import "@skiffyard/download/" as download;

def o as download.Options init download.defaultOptions();
$o.checksumUrl = "https://example.com/releases/1.2.0/SHA256SUMS";
def r as download.Result init download.downloadWith(
    "https://example.com/releases/1.2.0/app.tar.gz", "app.tar.gz", $o);
io.printf("%d bytes, sha256 %s\n", $r.bytes, $r.sha256);
```

## Requirements

Jennifer 0.29.0 or newer, the default `jennifer` binary (not
`jennifer-tiny`), and the `net` capability.

## Development

```sh
tools/check-all.sh                   # the full gate, as CI runs it
jennifer test src/download_test.j    # the test overlay
tools/check-docs.sh                  # docs against the code
jennifer run testdata/gen/signatures.j && jennifer fmt -w src/fixtures/signatures_test.j
                                     # regenerate the signature fixtures
tools/pack.sh dist                   # build the release archive
```

## Licence

LGPL-3.0-only, see [LICENSE](LICENSE). Copyright (C) 2026 mplx &lt;mplx@jennifer-lang.dev&gt;.

`tools/check-headers.sh` checks every source file's SPDX header against
`deck.toml`.
