# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
# pragma-jennifer-capability: net

/**
 * HTTP(S) downloads to a file over the bundled `http` module.
 *
 * The body is streamed into `<path>.part` (`http.openStream`), so memory use
 * does not grow with the file. The validator of the answer (a strong ETag,
 * else Last-Modified) is kept beside it in `<path>.part.meta`; a later call
 * resumes the part with `Range` and `If-Range`, and a server that ignores the
 * range or reports a changed file starts it over. Transient failures (a
 * transport error, a timeout, a cut body, 408, 429, 5xx) are retried with a
 * doubling backoff, resuming where the part ends; mirrors are tried in order.
 * When the part is complete it is checked (a sha256 from the caller or from
 * a `SHA256SUMS` / `*.sha256` file, an optional Ed25519 signature in raw,
 * signify or minisign form) and renamed into place. A part that fails the
 * check is deleted.
 *
 * Every failure of the deck's own is a `DownloadError` (kind "download"),
 * with a `reason`. The generic kinds pass on unchanged: a reached cap is
 * "limit", a read past the idle timeout "timeout", a connection closed mid
 * body "closed", a cancelled task "cancelled", a transport failure the
 * `net.NetError` (kind "net"); a malformed answer keeps the `http` module's
 * kind "http".
 *
 * @module download
 * @see https://www.rfc-editor.org/rfc/rfc9110#name-range-requests
 * @see https://jedisct1.github.io/minisign/
 * @example
 *   def r as download.Result init download.download(
 *       "https://example.com/app.tar.gz", "app.tar.gz");
 *   io.printf("%d bytes, sha256 %s\n", $r.bytes, $r.sha256);
 */
use binary;
use channel;
use convert;
use crypto;
use encoding;
use fs;
use hash;
use json;
use maps;
use math;
use net;
use regex;
use strings;
use time;
import "http.j" as http;
import "uri.j" as uri;

/** The `kind` of every error the deck throws itself. */
export def const ERROR_KIND as string init "download";

/** The size cap a `maxBytes` of 0 stands for: 1 GiB. */
export def const DEFAULT_MAX_BYTES as int init 1073741824;

/** The most a checksum file may hold: 1 MiB. */
export def const CHECKSUM_MAX_BYTES as int init 1048576;

/** The most a signature file may hold: 16 KiB. */
export def const SIGNATURE_MAX_BYTES as int init 16384;

/**
 * The largest file a signature over the whole file (raw, signify, minisign
 * legacy) is checked on, since that file is read into memory: 256 MiB. A
 * minisign prehashed signature, or one over the checksum file, has no such
 * bound.
 */
export def const SIGNED_MAX_BYTES as int init 268435456;

/** The suffix of the part file beside the target path. */
export def const PART_SUFFIX as string init ".part";

/** The suffix of the validator file beside the target path. */
export def const META_SUFFIX as string init ".part.meta";

# The first backoff a `backoffMs` of 0 stands for.
def const DEFAULT_BACKOFF_MS as int init 250;

# The longest pause between two attempts.
def const MAX_BACKOFF_MS as int init 30000;

# The piece a file is hashed by.
def const HASH_PIECE as int init 1048576;

# Signature algorithm tags of signify and minisign: Ed25519 over the message,
# and minisign's Ed25519 over the BLAKE2b-512 of the message.
def const ALG_PLAIN as string init "Ed";
def const ALG_PREHASHED as string init "ED";

# Comment line prefixes of signify and minisign files.
def const UNTRUSTED as string init "untrusted comment: ";
def const TRUSTED as string init "trusted comment: ";

# Checksum file lines: GNU coreutils (`sha256sum`) and BSD tagged
# (`sha256sum --tag`, OpenBSD `sha256`).
def const GNU_LINE as string init '^([0-9a-fA-F]{64}) [ *](.+)$';
def const BSD_LINE as string init '^([A-Za-z0-9-]+) \((.*)\) = ([0-9a-fA-F]+)$';

/**
 * A failure of the deck's own. Every error of kind "download" is one, so its
 * fields are safe to read once the kind matches.
 *
 * `reason` says what failed: "input" (the caller's arguments, refused before
 * anything is sent), "status" (a non-2xx answer), "range" (a `206`, its
 * `Content-Range` or its body that does not fit the request), "redirect" (too
 * many hops, an `https` to `http` hop, a 3xx without `Location` or with a
 * malformed one), "checksum" (the sha256
 * of the file differs), "checksum-file" (a malformed checksum file, or no
 * entry for the file), "signature" (a malformed signature, or one that does
 * not verify), "state" (a malformed `.part.meta`).
 *
 * @field kind {string} always "download" (`ERROR_KIND`)
 * @field message {string} `download: <what went wrong>`; never a URL's query or credentials
 * @field reason {string} the failure class, see above
 * @field url {string} the URL concerned, without user info, query or fragment; "" for none
 * @field status {int} the HTTP status for "status", "redirect" and "range" (206), else 0
 * @field offset {int} the bytes in the part file when it failed (the `Range` start of a request)
 */
export def struct DownloadError {
    kind as string,
    message as string,
    reason as string,
    url as string,
    status as int,
    offset as int
};

/**
 * How a download runs. `Options{}` is up to 5 redirects and 3 retries, a
 * 1 GiB cap, a 30 s idle timeout and no checks; a literal names only the
 * fields it changes.
 *
 * @field mirrors {list of string} further URLs of the same file, tried in order when one fails
 * @field headers {map of string to string} request headers (not `Range` or `If-Range`);
 *   sent only to the origin (scheme, host, port) of the URL given to `download`, not to a
 *   mirror, checksum file, signature or redirect target at another one
 * @field sha256 {string} the expected sha256 in hex, "" for none
 * @field checksumUrl {string} the URL of a `SHA256SUMS` or `*.sha256` file, "" for none
 * @field checksumName {string} the entry to look up in it; "" for the last path segment of the URL
 * @field signatureUrl {string} the URL of a detached Ed25519 signature (raw, signify or
 *   minisign), "" for none
 * @field publicKey {string} the key the signature must verify with (a signify or minisign
 *   key, or 64 hex digits)
 * @field maxBytes {int} the largest file accepted, 0 = `DEFAULT_MAX_BYTES`, `math.MAX_INT` = none
 * @field timeoutMs {int} connect and idle timeout per read, 0 = 30 s, `math.MAX_INT` = no idle one
 * @field maxRedirects {int} 3xx hops followed per request (default 5), 0 = none
 * @field maxRetries {int} retries per URL after a transient failure (default 3), 0 = none
 * @field backoffMs {int} first pause before a retry (default 500), doubled per retry, at most 30 s;
 *   0 = 250
 * @field tlsOptions {net.TLSOptions} TLS settings for `https://` (a private CA)
 * @field progress {func} called with a `Progress` after each piece written; null for none
 */
export def struct Options {
    mirrors as list of string init [],
    headers as map of string to string init {},
    sha256 as string init "",
    checksumUrl as string init "",
    checksumName as string init "",
    signatureUrl as string init "",
    publicKey as string init "",
    maxBytes as int init 0,
    timeoutMs as int init 0,
    maxRedirects as int init 5,
    maxRetries as int init 3,
    backoffMs as int init 500,
    tlsOptions as net.TLSOptions init net.TLSOptions{},
    progress as func init null
};

/**
 * The state of a running download, passed to `Options.progress`.
 *
 * @field url {string} the URL being fetched, as given (the URL or a mirror)
 * @field received {int} the bytes in the part file so far
 * @field total {int} the size of the file, -1 when the server does not say
 * @field attempt {int} the attempt at this URL, from 1
 */
export def struct Progress {
    url as string,
    received as int,
    total as int,
    attempt as int
};

/**
 * A finished download.
 *
 * @field path {string} the file written
 * @field url {string} the URL that served it, as given (the URL or a mirror)
 * @field bytes {int} its size
 * @field sha256 {string} its sha256 in lowercase hex
 * @field resumed {bool} whether a part file from before was continued
 * @field attempts {int} the requests made at the URL that served it
 */
export def struct Result {
    path as string,
    url as string,
    bytes as int,
    sha256 as string,
    resumed as bool,
    attempts as int
};

# An Ed25519 public key; keyId is empty for a bare key.
def struct Key {
    pk as bytes,
    keyId as bytes
};

# A parsed signature. format is "raw", "signify" or "minisign".
def struct Signature {
    format as string,
    keyId as bytes,
    sig as bytes,
    prehashed as bool,
    trusted as string,
    globalSig as bytes
};

# The validator stored beside a part file, the size it came with and the
# `urlId` of the URL the part was fetched from, "" when the file names none.
def struct Meta {
    ifRange as string,
    total as int,
    url as string
};

# Where a part file stands before a request.
def struct PartState {
    offset as int,
    meta as Meta
};

# The checks a download makes, resolved before it starts.
def struct Plan {
    expected as string,
    fileSig as bytes,
    key as Key,
    signsFile as bool,
    prehashed as bool
};

# A stream after redirects, and the URL it came from.
def struct Opened {
    stream as http.Stream,
    url as string
};

# The outcome of one attempt: a refused answer (retried when its status is
# transient) or what was fetched.
def struct Outcome {
    failed as bool,
    failure as DownloadError,
    retryAfterMs as int,
    data as bytes,
    resumed as bool,
    attempts as int
};

# resumedOutcome is a successful attempt.
func resumedOutcome(resumed as bool) as Outcome {
    def out as Outcome;
    $out.resumed = $resumed;
    return $out;
}

# rawSignature is a bare Ed25519 signature.
func rawSignature(sig as bytes) as Signature {
    def s as Signature;
    $s.format = "raw";
    $s.sig = $sig;
    return $s;
}

# A Content-Range: first and last byte, and the total (-1 for `*`).
def struct ContentRange {
    first as int,
    last as int,
    total as int
};

# --- errors ----------------------------------------------------------------

# failure builds the deck's error.
func failure(
    reason as string,
    url as string,
    status as int,
    offset as int,
    message as string) as DownloadError {
    return DownloadError{
        kind: ERROR_KIND,
        message: "download: " + $message,
        reason: $reason,
        url: safeUrl($url),
        status: $status,
        offset: $offset
    };
}

func fail(reason as string, url as string, status as int, offset as int, message as string) {
    throw failure($reason, $url, $status, $offset, $message);
}

func failInput(message as string) {
    fail("input", "", 0, 0, $message);
}

# overSigned refuses a file too large for its whole-file signature.
func overSigned() {
    throw Error{
        kind: "limit",
        message: "download: a whole-file signature is checked up to {SIGNED_MAX_BYTES} bytes"
    };
}

func overCap(cap as int) {
    throw Error{kind: "limit", message: "download: the file exceeds {$cap} bytes"};
}

# safeUrl is a URL without its user info, query and fragment, for error
# fields: a presigned or token URL keeps its secret there.
func safeUrl(url as string) as string {
    def cut as string init $url;
    for (def sep in ["#", "?"]) {
        def i as int init strings.indexOf($cut, $sep);
        if ($i >= 0) {
            $cut = $cut[0..$i];
        }
    }
    def scheme as int init strings.indexOf($cut, "://");
    if ($scheme < 0) {
        return "";
    }
    def rest as string init $cut[$scheme + 3..];
    def authority as string init $rest;
    def tail as string init "";
    def slash as int init strings.indexOf($rest, "/");
    if ($slash >= 0) {
        $authority = $rest[0..$slash];
        $tail = $rest[$slash..];
    }
    def at as int init strings.lastIndexOf($authority, "@");
    if ($at >= 0) {
        $authority = $authority[$at + 1..];
    }
    return $cut[0..$scheme + 3] + $authority + $tail;
}

# --- options ---------------------------------------------------------------

/**
 * The default options, `Options{}`.
 *
 * @return {Options} the options
 * @deprecated use `download.Options{}`; removed in the next minor release
 */
export func defaultOptions() as Options {
    return Options{};
}

func isHex(s as string, n as int) as bool {
    return len($s) == $n and regex.matches('^[0-9a-fA-F]+$', $s);
}

func isWebUrl(url as string) as bool {
    def low as string init strings.lower($url);
    return strings.startsWith($low, "http://") or strings.startsWith($low, "https://");
}

# checkUrl refuses a URL `http` would refuse, without quoting it.
func checkUrl(url as string, what as string) {
    if (not isWebUrl($url)) {
        failInput("{$what} is not an http:// or https:// URL");
    }
    def u as uri.Uri;
    try {
        $u = uri.parse($url);
    } catch (e) {
        if ($e.kind != "uri") {
            throw $e;
        }
        failInput("{$what} is malformed");
    }
    if ($u.host == "") {
        failInput("{$what} has no host");
    }
}

# checked validates a call's arguments and resolves the zero defaults.
func checked(url as string, target as string, options as Options) as Options {
    def o as Options init $options;
    checkUrl($url, "the URL");
    for (def i in 0..len($o.mirrors)) {
        checkUrl($o.mirrors[$i], "mirror {$i + 1}");
    }
    if ($target == "" or strings.endsWith($target, "/")) {
        failInput("the path must name a file");
    }
    for (def n in [$o.maxBytes, $o.timeoutMs, $o.maxRedirects, $o.maxRetries, $o.backoffMs]) {
        if ($n < 0) {
            failInput("a negative number in Options");
        }
    }
    for (def name in $o.headers) {
        def low as string init strings.lower($name);
        if ($low == "range" or $low == "if-range") {
            failInput("the {$name} header is the deck's own");
        }
    }
    if ($o.sha256 != "" and not isHex($o.sha256, 64)) {
        failInput("sha256 is not 64 hex digits");
    }
    if ($o.checksumUrl != "") {
        checkUrl($o.checksumUrl, "checksumUrl");
    } elseif ($o.checksumName != "") {
        failInput("checksumName without checksumUrl");
    }
    if (strings.contains($o.checksumName, "\n")) {
        failInput("checksumName holds a line break");
    }
    if ($o.signatureUrl != "") {
        checkUrl($o.signatureUrl, "signatureUrl");
        if ($o.publicKey == "") {
            failInput("signatureUrl without publicKey");
        }
    } elseif ($o.publicKey != "") {
        failInput("publicKey without signatureUrl");
    }
    if ($o.maxBytes == 0) {
        $o.maxBytes = DEFAULT_MAX_BYTES;
    }
    if ($o.backoffMs == 0) {
        $o.backoffMs = DEFAULT_BACKOFF_MS;
    }
    return $o;
}

# --- requests --------------------------------------------------------------

func isRedirect(status as int) as bool {
    return $status == 301 or $status == 302 or $status == 303 or $status == 307 or $status == 308;
}

# originOf is scheme, host and port, the port spelled out.
func originOf(url as string) as string {
    def u as uri.Uri init uri.parse($url);
    def scheme as string init strings.lower($u.scheme);
    def port as string init $u.port;
    if ($port == "" and $scheme == "https") {
        $port = "443";
    } elseif ($port == "") {
        $port = "80";
    }
    return $scheme + "://" + strings.lower($u.host) + ":" + $port;
}

# ownHeaders is the request headers without the caller's: what crosses to
# another origin.
func ownHeaders(headers as map of string to string) as map of string to string {
    def out as map of string to string init {};
    for (def name in ["Range", "If-Range"]) {
        if (maps.has($headers, $name)) {
            $out[$name] = $headers[$name];
        }
    }
    return $out;
}

# headersFor is the caller's headers when `target` has the origin of `url`, the
# download's own URL, else none: they are meant for that origin.
func headersFor(
    url as string,
    target as string,
    headers as map of string to string) as map of string to string {
    if (originOf($target) == originOf($url)) {
        return $headers;
    }
    return {};
}

# nextHop is where a 3xx points: its Location resolved against the URL it
# answered, which must be http or https and, from https, https again.
func nextHop(cur as string, s as http.Stream, offset as int) as string {
    def location as string init "";
    if (maps.has($s.headers, "location")) {
        $location = strings.trim($s.headers["location"]);
    }
    if ($location == "") {
        fail("redirect", $cur, $s.status, $offset, "HTTP {$s.status} without a Location");
    }
    def next as string init "";
    def host as string init "";
    try {
        $next = uri.resolve($cur, $location);
        $host = uri.parse($next).host;
    } catch (e) {
        if ($e.kind != "uri") {
            throw $e;
        }
        fail("redirect", $cur, $s.status, $offset, "a malformed Location");
    }
    if (not isWebUrl($next)) {
        fail("redirect", $cur, $s.status, $offset, "a redirect to a URL that is not http or https");
    }
    if ($host == "") {
        fail("redirect", $cur, $s.status, $offset, "a redirect to a URL without a host");
    }
    if (strings.startsWith(strings.lower($cur), "https:") and
        strings.startsWith(strings.lower($next), "http:")) {
        fail("redirect", $cur, $s.status, $offset, "a redirect from https to http");
    }
    return $next;
}

# openFollowing sends a GET and follows up to maxRedirects 3xx hops.
func openFollowing(
    url as string,
    headers as map of string to string,
    o as Options,
    offset as int) as Opened {
    def ho as http.Options;
    $ho.timeoutMs = $o.timeoutMs;
    $ho.maxBytes = $o.maxBytes;
    $ho.tlsOptions = $o.tlsOptions;
    def cur as string init $url;
    def hdrs as map of string to string init $headers;
    def hop as int init 0;
    while (true) {
        def s as http.Stream init http.openStream("GET", $cur, $hdrs, "", $ho);
        if (not isRedirect($s.status)) {
            return Opened{stream: $s, url: $cur};
        }
        http.closeStream($s);
        if ($hop == $o.maxRedirects) {
            fail("redirect", $cur, $s.status, $offset, "more than {$o.maxRedirects} redirects");
        }
        def next as string init nextHop($cur, $s, $offset);
        if (originOf($next) != originOf($cur)) {
            $hdrs = ownHeaders($hdrs);
        }
        $cur = $next;
        $hop = $hop + 1;
    }
    fail("redirect", $cur, 0, $offset, "more than {$o.maxRedirects} redirects");
}

# retryAfterMs reads a Retry-After of delay-seconds; 0 when absent or a date.
func retryAfterMs(headers as map of string to string) as int {
    if (not maps.has($headers, "retry-after")) {
        return 0;
    }
    def v as string init strings.trim($headers["retry-after"]);
    if (not regex.matches('^[0-9]{1,6}$', $v)) {
        return 0;
    }
    return convert.toInt($v) * 1000;
}

# refused closes a stream whose status the caller cannot use.
func refused(op as Opened, offset as int) as Outcome {
    http.closeStream($op.stream);
    def s as http.Stream init $op.stream;
    def out as Outcome;
    $out.failed = true;
    $out.failure = failure(
        "status",
        $op.url,
        $s.status,
        $offset,
        strings.trim("HTTP {$s.status} {$s.statusText}"));
    $out.retryAfterMs = retryAfterMs($s.headers);
    return $out;
}

func transientStatus(status as int) as bool {
    return $status == 408 or $status == 429 or $status >= 500;
}

# pause waits before retry `attempt` (from 0): the backoff doubled per retry,
# or the server's Retry-After when longer, at most MAX_BACKOFF_MS.
func pause(o as Options, attempt as int, serverMs as int) {
    def ms as int init $o.backoffMs;
    for (def i in 0..$attempt) {
        if ($ms < MAX_BACKOFF_MS) {
            $ms = $ms * 2;
        }
    }
    if ($serverMs > $ms) {
        $ms = $serverMs;
    }
    if ($ms > MAX_BACKOFF_MS) {
        $ms = MAX_BACKOFF_MS;
    }
    time.sleep(time.fromMilliseconds($ms));
}

# retrying runs `once(url, target, o, attempt, mark)` until it succeeds,
# retrying a transient failure up to maxRetries times. A transport failure is
# transient but for TLS; so are a timeout, a body cut short and a 408, 429 or
# 5xx. A throw from the progress callback is not classified: `once` puts a
# value in `mark` before it passes the throw on, and so it passes on here.
func retrying(
    url as string,
    target as string,
    o as Options,
    once as func,
    mark as channel of bool) as Outcome {
    def attempt as int init 0;
    while (true) {
        def out as Outcome;
        def thrown as bool init false;
        try {
            $out = $once($url, $target, $o, $attempt, $mark);
        } catch (e) {
            if (channel.size($mark) > 0) {
                throw $e;
            }
            def again as bool init $e.kind == "timeout" or $e.kind == "closed";
            if ($e.kind == "net") {
                def ne as net.NetError init $e;
                $again = $ne.reason != "tls";
            }
            if (not $again or $attempt >= $o.maxRetries) {
                throw $e;
            }
            $thrown = true;
        }
        if (not $thrown and not $out.failed) {
            $out.attempts = $attempt + 1;
            return $out;
        }
        def refusal as DownloadError init $out.failure;
        if (not $thrown and (not transientStatus($refusal.status) or $attempt >= $o.maxRetries)) {
            throw $refusal;
        }
        pause($o, $attempt, $out.retryAfterMs);
        $attempt = $attempt + 1;
    }
    throw Error{kind: "runtime", message: "download: unreachable"};
}

# smallOnce fetches a checksum or signature file whole, under o.maxBytes.
func smallOnce(
    url as string,
    target as string,
    o as Options,
    attempt as int,
    mark as channel of bool) as Outcome {
    def op as Opened init openFollowing($url, $o.headers, $o, 0);
    if ($op.stream.status != 200) {
        return refused($op, 0);
    }
    def s as http.Stream init $op.stream;
    defer http.closeStream($s);
    def parts as list of bytes init [];
    while (true) {
        def r as http.StreamRead init http.readStream($s);
        $s = $r.stream;
        if ($r.done) {
            break;
        }
        $parts[] = $r.data;
    }
    def out as Outcome;
    $out.data = binary.join($parts);
    return $out;
}

# fetchSmall fetches a checksum or signature file of at most `cap` bytes, with
# the caller's headers when it is at the origin of `origin`.
func fetchSmall(url as string, cap as int, o as Options, origin as string) as bytes {
    def small as Options init $o;
    $small.maxBytes = $cap;
    $small.headers = headersFor($origin, $url, $o.headers);
    return retrying($url, "", $small, smallOnce, channel.make(1)).data;
}

# --- the part file ---------------------------------------------------------

func partOf(target as string) as string {
    return $target + PART_SUFFIX;
}

func metaOf(target as string) as string {
    return $target + META_SUFFIX;
}

func removeIfThere(file as string) {
    if (fs.exists($file)) {
        fs.remove($file);
    }
}

/**
 * Delete the part file and validator file of a target path, if there are
 * any, so the next download of it starts from zero. The target is left
 * alone.
 *
 * @param path {string} the target path given to `download`
 * @return {null} nothing
 */
export func discard(path as string) as null {
    removeIfThere(partOf($path));
    removeIfThere(metaOf($path));
    removeIfThere(metaOf($path) + ".tmp");
    removeIfThere(partOf($path) + ".tmp");
}

# urlId names a URL in a validator file: its sha256, since the URL itself may
# hold a token.
func urlId(url as string) as string {
    return hexOf(hash.compute("sha256", asciiOf($url)));
}

# readMeta reads a validator file, which must be the deck's own JSON. One
# without a `url` is a part of unknown origin.
func readMeta(target as string) as Meta {
    def file as string init metaOf($target);
    def v as json.Value;
    try {
        $v = json.decode(fs.readString($file));
    } catch (e) {
        if ($e.kind != "json" and $e.kind != "fs") {
            throw $e;
        }
        fail("state", "", 0, 0, "{$file} is not a validator file: delete it and its part file");
    }
    def known as int init 2;
    def named as bool init json.typeOf($v, "") == "map" and json.has($v, "/url");
    if ($named) {
        $known = 3;
    }
    def ok as bool init json.typeOf($v, "") == "map" and len(json.keys($v, "")) == $known;
    $ok = $ok and json.typeOf($v, "/ifRange") == "string" and json.typeOf($v, "/total") == "int";
    $ok = $ok and (not $named or json.typeOf($v, "/url") == "string");
    if (not $ok) {
        fail("state", "", 0, 0, "{$file} is not a validator file: delete it and its part file");
    }
    def m as Meta init Meta{
        ifRange: json.asString($v, "/ifRange"),
        total: json.asInt($v, "/total"),
        url: ""
    };
    if ($named) {
        $m.url = json.asString($v, "/url");
    }
    return $m;
}

# writeMeta replaces the validator file atomically.
func writeMeta(target as string, m as Meta) {
    def tmp as string init metaOf($target) + ".tmp";
    fs.writeString($tmp, json.encode($m));
    fs.rename($tmp, metaOf($target));
}

# storeValidator writes the validator file of a new answer from `url`, or
# drops an older one when the answer has no validator.
func storeValidator(target as string, validator as string, total as int, url as string) {
    if ($validator == "") {
        removeIfThere(metaOf($target));
        return;
    }
    writeMeta($target, Meta{ifRange: $validator, total: $total, url: urlId($url)});
}

# isChecked says whether the finished file is checked against a digest or a
# signature.
func isChecked(o as Options) as bool {
    return $o.sha256 != "" or $o.checksumUrl != "" or $o.signatureUrl != "";
}

# partState is what a part file can be resumed from at `url`: its size when it
# has a validator, else 0 (the part is then written over). Equal validators of
# two servers do not prove equal files, so another URL's part is resumed only
# when the file is `checked` once complete.
func partState(target as string, url as string, checked as bool) as PartState {
    def none as PartState init PartState{offset: 0, meta: Meta{ifRange: "", total: -1, url: ""}};
    if (not fs.isFile(partOf($target)) or not fs.isFile(metaOf($target))) {
        return $none;
    }
    def m as Meta init readMeta($target);
    if ($m.ifRange == "" or (not $checked and $m.url != urlId($url))) {
        return $none;
    }
    return PartState{offset: fs.stat(partOf($target)).size, meta: $m};
}

# noteMixed drops the URL from the validator file of a part about to take bytes
# from another one: only a checked download may resume it then.
func noteMixed(target as string, m as Meta, url as string) {
    if ($m.url != urlId($url)) {
        writeMeta($target, Meta{ifRange: $m.ifRange, total: $m.total, url: ""});
    }
}

# validatorOf is the If-Range value an answer allows: a strong ETag, else
# Last-Modified, else "" (the part cannot be resumed).
func validatorOf(headers as map of string to string) as string {
    if (maps.has($headers, "etag")) {
        def tag as string init strings.trim($headers["etag"]);
        if ($tag != "" and not strings.startsWith($tag, "W/")) {
            return $tag;
        }
    }
    if (maps.has($headers, "last-modified")) {
        return strings.trim($headers["last-modified"]);
    }
    return "";
}

func toCount(digits as string) as int {
    if (len($digits) > 18) {
        return -1;
    }
    return convert.toInt($digits);
}

# rangeOf reads a 206's Content-Range: `bytes first-last/total` (or `/*`),
# which must run from `offset` to the end of the file. With `*` the end is
# the size stored with the validator, `known`; with none (-1) it cannot be
# told, and the range is refused.
func rangeOf(op as Opened, offset as int, known as int) as ContentRange {
    def h as map of string to string init $op.stream.headers;
    def value as string init "";
    if (maps.has($h, "content-range")) {
        $value = strings.trim($h["content-range"]);
    }
    def m as regex.Match init regex.find('^bytes ([0-9]+)-([0-9]+)/([0-9]+|\*)$', $value);
    if ($m.start < 0) {
        http.closeStream($op.stream);
        fail("range", $op.url, 206, $offset, "a 206 without a single-range Content-Range");
    }
    def total as int init -1;
    if ($m.groups[2] != "*") {
        $total = toCount($m.groups[2]);
    }
    def cr as ContentRange init ContentRange{
        first: toCount($m.groups[0]),
        last: toCount($m.groups[1]),
        total: $total
    };
    def fits as bool init $cr.first == $offset and $cr.last >= $cr.first;
    def end as int init $cr.total;
    if ($m.groups[2] == "*") {
        $end = $known;
    }
    $fits = $fits and $end > 0 and $cr.last == $end - 1;
    if (not $fits) {
        http.closeStream($op.stream);
        fail(
            "range",
            $op.url,
            206,
            $offset,
            "Content-Range {$value} does not answer the range from byte {$offset}");
    }
    return $cr;
}

# unsatisfiedTotal reads a 416's `Content-Range: bytes */total`, -1 if none.
func unsatisfiedTotal(headers as map of string to string) as int {
    if (not maps.has($headers, "content-range")) {
        return -1;
    }
    def m as regex.Match init regex.find(
        '^bytes \*/([0-9]+)$',
        strings.trim($headers["content-range"]));
    if ($m.start < 0) {
        return -1;
    }
    return toCount($m.groups[0]);
}

# contentLength is the announced size, -1 if none. A repeated header arrives as
# a comma list; `http` has checked that its members are equal numbers.
func contentLength(headers as map of string to string) as int {
    if (not maps.has($headers, "content-length")) {
        return -1;
    }
    return toCount(strings.trim(strings.split($headers["content-length"], ",")[0]));
}

# cutPart cuts the part file back to its first `size` bytes, the size it had
# before a 206 whose body did not fit its range: the bytes up to `size` are
# copied to a temporary file, which replaces the part.
func cutPart(target as string, size as int) {
    def tmp as string init partOf($target) + ".tmp";
    def src as fs.File init fs.open(partOf($target), "read");
    defer fs.close($src);
    def dst as fs.File init fs.open($tmp, "write");
    defer fs.close($dst);
    def left as int init $size;
    while ($left > 0) {
        def piece as bytes init fs.readBytes($src, math.min($left, HASH_PIECE));
        if (len($piece) == 0) {
            break;
        }
        fs.writeBytes($dst, $piece);
        $left = $left - len($piece);
    }
    fs.sync($dst);
    fs.rename($tmp, partOf($target));
}

# misfit fails a 206 whose body does not fit its range, the part cut back to
# the `size` it had before.
func misfit(target as string, url as string, size as int, message as string) {
    cutPart($target, $size);
    fail("range", $url, 206, $size, $message);
}

# report calls the progress callback. Its throw passes on unchanged, `mark`
# holding a value to tell `retrying` and `download` not to classify it.
func report(progress as func, p as Progress, mark as channel of bool) {
    try {
        $progress($p);
    } catch (e) {
        channel.send($mark, true);
        throw $e;
    }
}

# fileOnce makes one request for the file and streams the answer into the
# part file, resuming it when it has a validator.
func fileOnce(
    url as string,
    target as string,
    o as Options,
    attempt as int,
    mark as channel of bool) as Outcome {
    def st as PartState init partState($target, $url, isChecked($o));
    if ($st.offset > $o.maxBytes) {
        overCap($o.maxBytes);
    }
    def headers as map of string to string init $o.headers;
    if ($st.offset > 0) {
        $headers["Range"] = "bytes={$st.offset}-";
        $headers["If-Range"] = $st.meta.ifRange;
    }
    def op as Opened init openFollowing($url, $headers, $o, $st.offset);
    def s as http.Stream init $op.stream;
    defer http.closeStream($s);
    def offset as int init 0;
    def total as int init -1;
    def body as int init -1;
    def mode as string init "write";
    def validator as string init "";
    if ($s.status == 206 and $st.offset == 0) {
        fail("range", $op.url, 206, 0, "a 206 to a request without Range");
    } elseif ($s.status == 206) {
        def cr as ContentRange init rangeOf($op, $st.offset, $st.meta.total);
        if ($st.meta.total >= 0 and $cr.total >= 0 and $cr.total != $st.meta.total) {
            fail(
                "range",
                $op.url,
                206,
                $st.offset,
                "the size changed from {$st.meta.total} to {$cr.total} under the same validator");
        }
        $offset = $st.offset;
        $total = $cr.last + 1;
        $body = $cr.last - $cr.first + 1;
        $mode = "append";
        noteMixed($target, $st.meta, $url);
    } elseif ($s.status == 416 and $st.offset > 0) {
        def size as int init unsatisfiedTotal($s.headers);
        if ($size == $st.offset and ($st.meta.total < 0 or $st.meta.total == $size)) {
            return resumedOutcome(true);
        }
        discard($target);
        return fileOnce($url, $target, $o, $attempt, $mark);
    } elseif ($s.status == 200) {
        $total = contentLength($s.headers);
        $validator = validatorOf($s.headers);
    } else {
        return refused($op, $st.offset);
    }
    if ($total > $o.maxBytes) {
        overCap($o.maxBytes);
    }
    def f as fs.File init fs.open(partOf($target), $mode);
    defer fs.close($f);
    # Only once the old bytes are gone: they must never meet the new validator.
    if ($mode == "write") {
        storeValidator($target, $validator, $total, $url);
    }
    def got as int init 0;
    while (true) {
        def r as http.StreamRead init http.readStream($s);
        $s = $r.stream;
        if ($r.done) {
            break;
        }
        if ($body >= 0 and $got + len($r.data) > $body) {
            fs.close($f);
            misfit($target, $op.url, $offset, "a 206 body longer than its range of {$body}");
        }
        if ($offset + $got + len($r.data) > $o.maxBytes) {
            overCap($o.maxBytes);
        }
        fs.writeBytes($f, $r.data);
        $got = $got + len($r.data);
        if ($o.progress != null) {
            report(
                $o.progress,
                Progress{url: $url, received: $offset + $got, total: $total, attempt: $attempt + 1},
                $mark);
        }
    }
    fs.sync($f);
    if ($body >= 0 and $got != $body) {
        fs.close($f);
        misfit($target, $op.url, $offset, "a 206 body of {$got} bytes for a range of {$body}");
    }
    return resumedOutcome($mode == "append");
}

# --- checksums -------------------------------------------------------------

func hexOf(b as bytes) as string {
    return encoding.toText("hex", $b);
}

# digestFile hashes a file a piece at a time.
func digestFile(algo as string, file as string) as bytes {
    def h as hash.Stream init hash.stream($algo);
    def f as fs.File init fs.open($file, "read");
    defer fs.close($f);
    while (true) {
        def piece as bytes init fs.readBytes($f, HASH_PIECE);
        if (len($piece) == 0) {
            break;
        }
        hash.update($h, $piece);
    }
    return hash.finalize($h);
}

/**
 * The sha256 of a file, read a piece at a time.
 *
 * @param path {string} the file
 * @return {string} its sha256 in lowercase hex
 * @throws {Error} the `fs` library's error for a missing or unreadable file
 */
export func fileSha256(path as string) as string {
    return hexOf(digestFile("sha256", $path));
}

# unescapeName undoes GNU's escaping of a name with a backslash or line break.
func unescapeName(name as string, line as int) as string {
    if (not regex.matches('^([^\\]|\\[\\n])*$', $name)) {
        fail("checksum-file", "", 0, 0, "line {$line}: a bad escape in the file name");
    }
    def parts as list of string init [];
    for (def part in strings.split($name, "\\\\")) {
        $parts[] = strings.replace($part, "\\n", "\n");
    }
    return strings.join($parts, "\\");
}

/**
 * The sha256 a checksum file gives for a name. The file is read strictly:
 * every line must be a GNU `sha256sum` line (`<hex>  <name>` or
 * `<hex> *<name>`, a leading `\` for an escaped name) or a BSD tagged line
 * (`SHA256 (<name>) = <hex>`; other algorithms' tagged lines are skipped). A
 * file of one bare 64-digit hex line gives that digest for any name. A name
 * matches as written or with a leading `./`. LF or CRLF line ends; no blank
 * lines.
 *
 * @param text {string} the checksum file
 * @param name {string} the file name to look up
 * @return {string} the sha256 in lowercase hex
 * @throws {DownloadError} reason "checksum-file" for a malformed file or a missing entry;
 *   "input" for an empty name
 */
export func checksumFor(text as string, name as string) as string {
    if ($name == "" or strings.contains($name, "\n")) {
        failInput("the checksum name must be one non-empty line");
    }
    def lines as list of string init strings.split($text, "\n");
    if (len($lines) > 1 and $lines[len($lines) - 1] == "") {
        $lines = $lines[0..len($lines) - 1];
    }
    def found as string init "";
    for (def i in 0..len($lines)) {
        def line as string init strings.trimSuffix($lines[$i], "\r");
        def n as int init $i + 1;
        if (len($lines) == 1 and isHex($line, 64)) {
            return strings.lower($line);
        }
        def entry as string init "";
        def digest as string init "";
        def gnu as regex.Match init regex.find(GNU_LINE, strings.trimPrefix($line, "\\"));
        def bsd as regex.Match init regex.find(BSD_LINE, $line);
        if ($gnu.start == 0) {
            $digest = $gnu.groups[0];
            $entry = $gnu.groups[1];
            if (strings.startsWith($line, "\\")) {
                $entry = unescapeName($entry, $n);
            }
        } elseif ($bsd.start == 0 and $bsd.groups[0] == "SHA256") {
            if (not isHex($bsd.groups[2], 64)) {
                fail(
                    "checksum-file",
                    "",
                    0,
                    0,
                    "line {$n}: a SHA256 digest that is not 64 hex digits");
            }
            $digest = $bsd.groups[2];
            $entry = $bsd.groups[1];
        } elseif ($bsd.start != 0) {
            fail("checksum-file", "", 0, 0, "line {$n} is not a checksum line");
        }
        if ($digest != "" and ($entry == $name or $entry == "./" + $name)) {
            $digest = strings.lower($digest);
            if ($found != "" and $found != $digest) {
                fail("checksum-file", "", 0, 0, "two different digests for {$name}");
            }
            $found = $digest;
        }
    }
    if ($found == "") {
        fail("checksum-file", "", 0, 0, "no sha256 for {$name}");
    }
    return $found;
}

# nameOf is the last path segment of a URL, percent-decoded.
func nameOf(url as string) as string {
    def name as string init "";
    try {
        def p as string init uri.parse($url).path;
        $name = uri.decode($p[strings.lastIndexOf($p, "/") + 1..]);
    } catch (e) {
        if ($e.kind != "uri") {
            throw $e;
        }
        failInput("the URL's file name is not valid percent-encoding: set checksumName");
    }
    if ($name == "") {
        failInput("the URL ends in no file name: set checksumName");
    }
    return $name;
}

# --- signatures ------------------------------------------------------------

func base64Of(text as string, reason as string, url as string, what as string) as bytes {
    try {
        return encoding.fromText("base64", $text);
    } catch (e) {
        if ($e.kind != "encoding") {
            throw $e;
        }
    }
    fail($reason, $url, 0, 0, "{$what}: not base64");
    return encoding.encode("utf-8", "");
}

func asciiOf(s as string) as bytes {
    return encoding.encode("utf-8", $s);
}

# keyOf reads a public key: a signify or minisign key file (comment line and
# key line), its key line alone, or 64 hex digits of a bare Ed25519 key.
func keyOf(text as string) as Key {
    def lines as list of string init strings.split(strings.trimSuffix($text, "\n"), "\n");
    def line as string init $lines[0];
    if (len($lines) == 2 and strings.startsWith($lines[0], UNTRUSTED)) {
        $line = $lines[1];
    } elseif (len($lines) != 1) {
        failInput("the public key is not a signify or minisign key");
    }
    if (isHex($line, 64)) {
        def none as bytes;
        return Key{pk: encoding.fromText("hex", $line), keyId: $none};
    }
    def raw as bytes init base64Of($line, "input", "", "the public key");
    if (len($raw) != 42 or $raw[0..2] != asciiOf(ALG_PLAIN)) {
        failInput("the public key is not an Ed25519 signify or minisign key");
    }
    return Key{pk: $raw[10..42], keyId: $raw[2..10]};
}

# signatureOf reads a signature: 64 raw bytes or their base64 line, a signify
# file (comment line, signature line) or a minisign file (comment line,
# signature line, trusted comment, global signature).
func signatureOf(data as bytes, url as string) as Signature {
    if (len($data) == 64 and not binary.startsWith($data, asciiOf(UNTRUSTED))) {
        return rawSignature($data);
    }
    def text as string init "";
    try {
        $text = encoding.decode("utf-8", $data);
    } catch (e) {
        if ($e.kind != "encoding") {
            throw $e;
        }
        fail("signature", $url, 0, 0, "the signature is neither 64 bytes nor text");
    }
    def lines as list of string init strings.split(strings.trimSuffix($text, "\n"), "\n");
    if (len($lines) == 1) {
        def sig as bytes init base64Of($lines[0], "signature", $url, "the signature");
        if (len($sig) != 64) {
            fail("signature", $url, 0, 0, "a one-line signature must hold 64 bytes");
        }
        return rawSignature($sig);
    }
    if ((len($lines) != 2 and len($lines) != 4) or not strings.startsWith($lines[0], UNTRUSTED)) {
        fail("signature", $url, 0, 0, "the signature is not a signify or minisign file");
    }
    def raw as bytes init base64Of($lines[1], "signature", $url, "the signature line");
    if (len($raw) != 74) {
        fail("signature", $url, 0, 0, "the signature line does not hold an Ed25519 signature");
    }
    def alg as bytes init $raw[0..2];
    def s as Signature init rawSignature($raw[10..74]);
    $s.format = "signify";
    $s.keyId = $raw[2..10];
    if (len($lines) == 2) {
        if ($alg != asciiOf(ALG_PLAIN)) {
            fail("signature", $url, 0, 0, "a signify signature must be of algorithm Ed");
        }
        return $s;
    }
    if (not strings.startsWith($lines[2], TRUSTED)) {
        fail(
            "signature",
            $url,
            0,
            0,
            "the third line of a minisign signature must be its trusted comment");
    }
    if ($alg != asciiOf(ALG_PLAIN) and $alg != asciiOf(ALG_PREHASHED)) {
        fail("signature", $url, 0, 0, "a minisign signature must be of algorithm Ed or ED");
    }
    $s.format = "minisign";
    $s.prehashed = $alg == asciiOf(ALG_PREHASHED);
    $s.trusted = strings.trimPrefix($lines[2], TRUSTED);
    $s.globalSig = base64Of($lines[3], "signature", $url, "the global signature");
    if (len($s.globalSig) != 64) {
        fail("signature", $url, 0, 0, "the global signature does not hold 64 bytes");
    }
    return $s;
}

# problemWith checks a signature over `message` (already the BLAKE2b-512 of
# the file for a prehashed one) and says what is wrong, "" when it verifies.
func problemWith(s as Signature, k as Key, message as bytes) as string {
    if (len($s.keyId) > 0 and len($k.keyId) > 0 and $s.keyId != $k.keyId) {
        def signer as string init hexOf($s.keyId);
        def given as string init hexOf($k.keyId);
        return "signed by key {$signer}, not by the given key {$given}";
    }
    if (not crypto.verify("ed25519", $message, $s.sig, $k.pk)) {
        return "the signature does not verify";
    }
    if ($s.format == "minisign") {
        def signed as bytes init binary.concat($s.sig, asciiOf($s.trusted));
        if (not crypto.verify("ed25519", $signed, $s.globalSig, $k.pk)) {
            return "the trusted comment's signature does not verify";
        }
    }
    return "";
}

/**
 * Check an Ed25519 signature over a message held in memory. The signature is
 * 64 raw bytes or their base64 line, a signify signature file, or a minisign
 * signature file (legacy `Ed` or prehashed `ED`, the trusted comment's
 * global signature checked too). The key is a signify or minisign public key
 * (the file or its key line) or 64 hex digits; a key id in both must match.
 *
 * @param message {bytes} the signed data
 * @param signature {bytes} the signature file's content
 * @param publicKey {string} the public key
 * @return {bool} whether the signature verifies with the key
 * @throws {DownloadError} reason "signature" for a malformed signature, "input" for a malformed key
 */
export func verifySignature(message as bytes, signature as bytes, publicKey as string) as bool {
    def k as Key init keyOf($publicKey);
    def s as Signature init signatureOf($signature, "");
    def m as bytes init $message;
    if ($s.prehashed) {
        $m = hash.compute("blake2b-512", $message);
    }
    return problemWith($s, $k, $m) == "";
}

# fileProblem checks a signature over a file on disk.
func fileProblem(file as string, sig as bytes, k as Key, url as string) as string {
    def s as Signature init signatureOf($sig, $url);
    if ($s.prehashed) {
        return problemWith($s, $k, digestFile("blake2b-512", $file));
    }
    if (fs.stat($file).size > SIGNED_MAX_BYTES) {
        overSigned();
    }
    return problemWith($s, $k, fs.readBytes($file));
}

# --- the download ----------------------------------------------------------

# planChecks resolves the checks before the file is fetched: the checksum
# file and its signature are fetched and verified, a signature over the file
# fetched and parsed, so a bad one fails before the download.
func planChecks(url as string, o as Options) as Plan {
    def plan as Plan;
    $plan.expected = strings.lower($o.sha256);
    if ($o.publicKey != "") {
        $plan.key = keyOf($o.publicKey);
    }
    if ($o.checksumUrl == "") {
        if ($o.signatureUrl != "") {
            $plan.fileSig = fetchSmall($o.signatureUrl, SIGNATURE_MAX_BYTES, $o, $url);
            $plan.prehashed = signatureOf($plan.fileSig, $o.signatureUrl).prehashed;
            $plan.signsFile = true;
        }
        return $plan;
    }
    def name as string init $o.checksumName;
    if ($name == "") {
        $name = nameOf($url);
    }
    def sums as bytes init fetchSmall($o.checksumUrl, CHECKSUM_MAX_BYTES, $o, $url);
    if ($o.signatureUrl != "") {
        def s as Signature init signatureOf(
            fetchSmall($o.signatureUrl, SIGNATURE_MAX_BYTES, $o, $url),
            $o.signatureUrl);
        def signed as bytes init $sums;
        if ($s.prehashed) {
            $signed = hash.compute("blake2b-512", $sums);
        }
        def problem as string init problemWith($s, $plan.key, $signed);
        if ($problem != "") {
            fail("signature", $o.signatureUrl, 0, 0, "checksum file: " + $problem);
        }
    }
    def text as string init "";
    try {
        $text = encoding.decode("utf-8", $sums);
    } catch (e) {
        if ($e.kind != "encoding") {
            throw $e;
        }
        fail("checksum-file", $o.checksumUrl, 0, 0, "the checksum file is not UTF-8 text");
    }
    def listed as string init "";
    try {
        $listed = checksumFor($text, $name);
    } catch (e) {
        if ($e.kind != ERROR_KIND) {
            throw $e;
        }
        def de as DownloadError init $e;
        $de.url = safeUrl($o.checksumUrl);
        throw $de;
    }
    if ($plan.expected != "" and $plan.expected != $listed) {
        fail(
            "checksum",
            $o.checksumUrl,
            0,
            0,
            "the sha256 given differs from the checksum file's for {$name}");
    }
    $plan.expected = $listed;
    return $plan;
}

# checkPart verifies a complete part file; one that fails is deleted.
func checkPart(url as string, target as string, plan as Plan, digest as string, o as Options) {
    def size as int init fs.stat(partOf($target)).size;
    if ($plan.expected != "" and $digest != $plan.expected) {
        discard($target);
        fail(
            "checksum",
            $url,
            0,
            $size,
            "sha256 {$digest} differs from the expected {$plan.expected}");
    }
    if ($plan.signsFile) {
        def problem as string init fileProblem(
            partOf($target),
            $plan.fileSig,
            $plan.key,
            $o.signatureUrl);
        if ($problem != "") {
            discard($target);
            fail("signature", $url, 0, $size, $problem);
        }
    }
}

func dirOf(target as string) as string {
    def slash as int init strings.lastIndexOf($target, "/");
    if ($slash < 0) {
        return ".";
    }
    if ($slash == 0) {
        return "/";
    }
    return $target[0..$slash];
}

# finish renames a checked part into place and drops its validator.
func finish(target as string, url as string, digest as string, out as Outcome) as Result {
    def size as int init fs.stat(partOf($target)).size;
    fs.rename(partOf($target), $target);
    fs.syncDir(dirOf($target));
    removeIfThere(metaOf($target));
    return Result{
        path: $target,
        url: $url,
        bytes: $size,
        sha256: $digest,
        resumed: $out.resumed,
        attempts: $out.attempts
    };
}

/**
 * Download a URL to a file. The body goes into `<path>.part`; a part left by
 * an earlier call is resumed when its validator file says how (`Range` from
 * its size, `If-Range` with the stored validator). A part from another URL is
 * resumed only when a sha256, checksum file or signature checks the complete
 * file, else it starts over. A transient failure is
 * retried up to `maxRetries` times, resuming each time; a URL that still
 * fails, or answers 4xx, hands over to the next mirror. The complete part is
 * checked against the sha256 and signature the options ask for, then renamed
 * to `path`, replacing a file there. A part that fails a check is deleted;
 * one left by any other failure stays for the next call to resume.
 *
 * @param url {string} the http:// or https:// URL
 * @param path {string} the file to write
 * @param opts? {Options} mirrors, checks, caps, timeouts, retries, progress; left out,
 *   `Options{}`
 * @return {Result} the finished download
 * @throws {DownloadError} the deck's own failures (see `reason`); "limit", "timeout",
 *   "closed", "cancelled", "net", "http" and `fs` errors pass on
 */
export func download(url as string, path as string, opts? as Options) as Result {
    def o as Options init checked($url, $path, $opts);
    def plan as Plan init planChecks($url, $o);
    def urls as list of string init [$url];
    for (def m in $o.mirrors) {
        $urls[] = $m;
    }
    def mark as channel of bool init channel.make(1);
    # The signature's own cap applies while the file arrives, not after it.
    def bySignature as bool init $plan.signsFile and not $plan.prehashed and
        $o.maxBytes > SIGNED_MAX_BYTES;
    if ($bySignature) {
        $o.maxBytes = SIGNED_MAX_BYTES;
    }
    for (def i in 0..len($urls)) {
        try {
            def here as Options init $o;
            $here.headers = headersFor($url, $urls[$i], $o.headers);
            def out as Outcome init retrying($urls[$i], $path, $here, fileOnce, $mark);
            def digest as string init fileSha256(partOf($path));
            checkPart($urls[$i], $path, $plan, $digest, $o);
            return finish($path, $urls[$i], $digest, $out);
        } catch (e) {
            if (channel.size($mark) > 0) {
                throw $e;
            }
            if ($bySignature and $e.kind == "limit") {
                discard($path);
                overSigned();
            }
            def next as bool init $e.kind == "net" or $e.kind == "timeout" or $e.kind == "closed";
            $next = $next or $e.kind == "http";
            if ($e.kind == ERROR_KIND) {
                def de as DownloadError init $e;
                $next = $de.reason != "state" and $de.reason != "input";
            }
            if (not $next or $i == len($urls) - 1) {
                throw $e;
            }
        }
    }
    throw Error{kind: "runtime", message: "download: unreachable"};
}

/**
 * `download` under its earlier name.
 *
 * @param url {string} the http:// or https:// URL
 * @param path {string} the file to write
 * @param options {Options} mirrors, checks, caps, timeouts, retries, progress
 * @return {Result} the finished download
 * @throws {DownloadError} as `download`
 * @deprecated use `download.download`; removed in the next minor release
 */
export func downloadWith(url as string, path as string, options as Options) as Result {
    return download($url, $path, $options);
}
