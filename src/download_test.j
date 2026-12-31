# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0

/**
 * White-box tests for download: jennifer test src/download_test.j
 *
 * The downloads go to a fake server on a loopback port: a raw TCP listener
 * that answers each connection with the next scripted reply (a status line,
 * headers and a body, a body cut short, a close without an answer, or no
 * answer until the client gives up) and hands back the request heads it
 * read, so the tests check the `Range` and `If-Range` sent as well as the
 * file written. `@PORT@` in a reply's head becomes the server's port. Files
 * go to a fresh temporary directory per test. The signature fixtures come
 * from testdata/gen/signatures.j.
 */
use httpd;
use net;
use os;
use task;
use testing;
use uuid;

include "fixtures/signatures_test.j";

/** The payload as bytes. */
def const BODY as bytes init encoding.encode("utf-8", PAYLOAD);

/** Where `noteProgress` logs, one line per call. */
def const PROGRESS_LOG as string init os.tempDir() + "/download-progress-" + uuid.v4() + ".log";

/** One scripted reply. */
def struct Reply {
    head as string,
    body as bytes,
    cut as int,
    hold as bool
};

/** One request head as the fake read it. */
def struct Seen {
    target as string,
    headers as map of string to string
};

/** A running fake server. */
def struct Fake {
    lis as net.Listener,
    base as string,
    t as task of list of Seen
};

/**
 * Read a request head.
 *
 * @param c {net.Conn} the connection
 * @return {Seen} the request; an empty target if the client closed first
 */
func readHead(c as net.Conn) as Seen {
    def buf as bytes;
    def stop as bytes init encoding.encode("utf-8", "\r\n\r\n");
    while (binary.indexOf($buf, $stop) < 0) {
        def more as bytes init net.readBytes($c, 4096);
        if (len($more) == 0) {
            return Seen{target: "", headers: {}};
        }
        $buf = binary.concat($buf, $more);
    }
    def text as string init encoding.decode("utf-8", $buf[0..binary.indexOf($buf, $stop)]);
    def lines as list of string init strings.split($text, "\r\n");
    def h as map of string to string init {};
    for (def line in $lines[1..]) {
        def colon as int init strings.indexOf($line, ":");
        $h[strings.lower($line[0..$colon])] = strings.trim($line[$colon + 1..]);
    }
    return Seen{target: strings.split($lines[0], " ")[1], headers: $h};
}

/**
 * Give one reply on a connection.
 *
 * @param c {net.Conn} the connection
 * @param r {Reply} the reply
 * @param port {string} the listener's port, for `@PORT@`
 */
func answer(c as net.Conn, r as Reply, port as string) {
    if ($r.hold) {
        while (len(net.readBytes($c, 1024)) > 0) {
            # wait for the client to give up
        }
        return;
    }
    if ($r.head == "") {
        return;
    }
    def body as bytes init $r.body;
    if ($r.cut >= 0) {
        $body = $body[0..$r.cut];
    }
    def head as string init strings.replace($r.head, "@PORT@", $port);
    net.writeBytes($c, binary.concat(encoding.encode("utf-8", $head + "\r\n\r\n"), $body));
}

/**
 * Answer one connection per reply, in order.
 *
 * @param lis {net.Listener} the listener
 * @param port {string} the listener's port, for `@PORT@`
 * @param replies {list of Reply} the replies
 * @return {list of Seen} the requests
 */
func serveReplies(lis as net.Listener, port as string, replies as list of Reply) as list of Seen {
    def seen as list of Seen init [];
    for (def r in $replies) {
        def c as net.Conn init net.accept($lis);
        $seen[] = readHead($c);
        try {
            answer($c, $r, $port);
        } catch (e) { # lint-disable: L103
            # the client went away; the next reply still waits
        }
        net.close($c);
    }
    return $seen;
}

/**
 * Start a fake server with these replies.
 *
 * @param replies {list of Reply} the replies
 * @return {Fake} the server
 */
func fake(replies as list of Reply) as Fake {
    def lis as net.Listener init net.listen("127.0.0.1:0");
    def address as string init net.address($lis);
    def port as string init strings.split($address, ":")[1];
    def t as task of list of Seen init spawn {
        return serveReplies($lis, $port, $replies);
    };
    return Fake{lis: $lis, base: "http://" + $address, t: $t};
}

/**
 * Wait for a fake server to give every reply, then stop it. The wait is a
 * failure bound, not the thing tested.
 *
 * @param f {Fake} the server
 * @return {list of Seen} the requests it read
 */
func stopFake(f as Fake) as list of Seen {
    def seen as list of Seen init task.waitTimeout($f.t, 30000);
    net.close($f.lis);
    return $seen;
}

/**
 * A reply.
 *
 * @param status {string} the status code and reason
 * @param headers {list of string} header lines
 * @param body {bytes} the body
 * @return {Reply} the reply
 */
func reply(status as string, headers as list of string, body as bytes) as Reply {
    def head as string init "HTTP/1.1 " + $status;
    for (def h in $headers) {
        $head = $head + "\r\n" + $h;
    }
    return Reply{head: $head, body: $body, cut: -1, hold: false};
}

/**
 * A 200 with the payload.
 *
 * @param validators {list of string} ETag / Last-Modified header lines
 * @return {Reply} the reply
 */
func whole(validators as list of string) as Reply {
    def h as list of string init ["Content-Length: {len(BODY)}"];
    for (def v in $validators) {
        $h[] = $v;
    }
    return reply("200 OK", $h, BODY);
}

/**
 * A 206 with the payload from `first`.
 *
 * @param first {int} the first byte
 * @param etag {string} the ETag header line
 * @return {Reply} the reply
 */
func rest(first as int, etag as string) as Reply {
    def size as int init len(BODY);
    def last as int init $size - 1;
    def h as list of string init [
        "Content-Range: bytes {$first}-{$last}/{$size}",
        "Content-Length: {$size - $first}",
        $etag
    ];
    return reply("206 Partial Content", $h, BODY[$first..]);
}

/**
 * A bodiless reply.
 *
 * @param status {string} the status code and reason
 * @param headers {list of string} more header lines
 * @return {Reply} the reply
 */
func bare(status as string, headers as list of string) as Reply {
    def h as list of string init ["Content-Length: 0"];
    for (def line in $headers) {
        $h[] = $line;
    }
    return reply($status, $h, BODY[0..0]);
}

/**
 * A reply cut short after `n` body bytes.
 *
 * @param r {Reply} the reply
 * @param n {int} the body bytes sent
 * @return {Reply} the cut reply
 */
func cutAt(r as Reply, n as int) as Reply {
    def c as Reply init $r;
    $c.cut = $n;
    return $c;
}

/**
 * A connection closed without an answer.
 *
 * @return {Reply} the reply
 */
func hangUp() as Reply {
    return Reply{head: "", body: BODY[0..0], cut: -1, hold: false};
}

/**
 * A connection held open without an answer until the client closes.
 *
 * @return {Reply} the reply
 */
func stall() as Reply {
    return Reply{head: "", body: BODY[0..0], cut: -1, hold: true};
}

/**
 * A text body as a 200.
 *
 * @param text {string} the body
 * @return {Reply} the reply
 */
func textReply(text as string) as Reply {
    def b as bytes init encoding.encode("utf-8", $text);
    return reply("200 OK", ["Content-Length: {len($b)}"], $b);
}

/**
 * Options for a test: a 5 s timeout as a failure bound, no redirects or
 * retries, a 1 ms backoff.
 *
 * @return {Options} the options
 */
func quick() as Options {
    return Options{timeoutMs: 5000, maxRedirects: 0, maxRetries: 0, backoffMs: 1};
}

/**
 * A fresh temporary directory.
 *
 * @return {string} its path
 */
func scratch() as string {
    return fs.makeTempDir();
}

/**
 * The sha256 of the payload.
 *
 * @return {string} lowercase hex
 */
func payloadSha() as string {
    return encoding.toText("hex", hash.compute("sha256", BODY));
}

/**
 * Leave a part file of the payload's first `n` bytes with a validator.
 *
 * @param target {string} the target path
 * @param n {int} the bytes
 * @param ifRange {string} the stored validator
 * @param url {string} the URL the part came from
 */
func leavePart(target as string, n as int, ifRange as string, url as string) {
    fs.writeBytes(partOf($target), BODY[0..$n]);
    writeMeta($target, Meta{ifRange: $ifRange, total: len(BODY), url: urlId($url)});
}

/**
 * The reason of a caught deck error, checking its kind.
 *
 * @param e {DownloadError} the error
 * @return {string} its reason
 */
func reasonOf(e as DownloadError) as string {
    testing.assertEqual($e.kind, ERROR_KIND);
    return $e.reason;
}

/**
 * Fail a test whose call was meant to throw.
 */
func missed() {
    throw Error{kind: "test", message: "the call did not fail"};
}

/**
 * A progress callback that logs each call.
 *
 * @param p {Progress} the state
 */
func noteProgress(p as Progress) {
    fs.appendString(PROGRESS_LOG, "{$p.received}/{$p.total}/{$p.attempt}\n");
}

/**
 * A progress callback that stops a download.
 *
 * @param p {Progress} the state
 */
func stopEarly(p as Progress) {
    throw Error{kind: "stop", message: "stopped at {$p.received}"};
}

/**
 * A progress callback that throws a generic kind, as a transport would.
 *
 * @param p {Progress} the state
 */
func throwNet(p as Progress) {
    throw Error{kind: "net", message: "from the callback at {$p.received}"};
}

/**
 * A progress callback that throws a retried kind.
 *
 * @param p {Progress} the state
 */
func throwTimeout(p as Progress) {
    throw Error{kind: "timeout", message: "from the callback at {$p.received}"};
}

/**
 * Remove the progress log.
 */
func discardLog() {
    if (fs.exists(PROGRESS_LOG)) {
        fs.remove(PROGRESS_LOG);
    }
}

/**
 * A signature fixture as bytes.
 *
 * @param text {string} the fixture
 * @return {bytes} its bytes
 */
func sigBytes(text as string) as bytes {
    return encoding.encode("utf-8", $text);
}

/**
 * Call `download` with arguments it must refuse before sending.
 *
 * @param url {string} the URL
 * @param o {Options} the options
 */
func refusedInput(url as string, o as Options) {
    try {
        download($url, "app.bin", $o);
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "input");
        testing.assertFalse(strings.contains($e.message, "%zz"));
    }
}

# --- fresh downloads and resuming ------------------------------------------

func testFreshDownload() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([whole(['ETag: "v1"'])]);
    def r as Result init download($f.base + "/files/app.bin", $target, quick());
    def seen as list of Seen init stopFake($f);
    testing.assertEqual(fs.readBytes($target), BODY);
    testing.assertEqual($r.bytes, len(BODY));
    testing.assertEqual($r.sha256, payloadSha());
    testing.assertEqual($r.path, $target);
    testing.assertEqual($r.url, $f.base + "/files/app.bin");
    testing.assertFalse($r.resumed);
    testing.assertEqual($r.attempts, 1);
    testing.assertEqual($seen[0].target, "/files/app.bin");
    testing.assertFalse(maps.has($seen[0].headers, "range"));
    testing.assertFalse(fs.exists(partOf($target)));
    testing.assertFalse(fs.exists(metaOf($target)));
}

func testDownloadUsesTheDefaults() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([bare("302 Found", ["Location: /moved"]), whole([])]);
    def r as Result init download($f.base + "/app.bin", $dir + "/app.bin");
    def seen as list of Seen init stopFake($f);
    testing.assertEqual($seen[1].target, "/moved");
    testing.assertEqual($r.bytes, len(BODY));
    def o as Options init Options{};
    testing.assertEqual($o, defaultOptions());
    testing.assertEqual(
        [$o.maxRedirects, $o.maxRetries, $o.backoffMs, $o.maxBytes],
        [5, 3, 500, 0]);
}

func testResumeFromAPartFile() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([rest(100, 'ETag: "v1"')]);
    leavePart($target, 100, '"v1"', $f.base + "/app.bin");
    def r as Result init download($f.base + "/app.bin", $target, quick());
    def seen as list of Seen init stopFake($f);
    testing.assertEqual($seen[0].headers["range"], "bytes=100-");
    testing.assertEqual($seen[0].headers["if-range"], '"v1"');
    testing.assertEqual(fs.readBytes($target), BODY);
    testing.assertTrue($r.resumed);
    testing.assertFalse(fs.exists(metaOf($target)));
}

func testAChangedValidatorRestarts() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    fs.writeString(partOf($target), "stale bytes of an older file");
    def f as Fake init fake([whole(['ETag: "new"'])]);
    writeMeta($target, Meta{ifRange: '"old"', total: 999, url: urlId($f.base + "/app.bin")});
    def r as Result init download($f.base + "/app.bin", $target, quick());
    def seen as list of Seen init stopFake($f);
    testing.assertEqual($seen[0].headers["if-range"], '"old"');
    testing.assertEqual(fs.readBytes($target), BODY);
    testing.assertFalse($r.resumed);
}

func testAServerIgnoringRangeRestarts() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([whole(['ETag: "v1"'])]);
    leavePart($target, 50, '"v1"', $f.base + "/app.bin");
    def r as Result init download($f.base + "/app.bin", $target, quick());
    def seen as list of Seen init stopFake($f);
    testing.assertEqual($seen[0].headers["range"], "bytes=50-");
    testing.assertEqual(fs.readBytes($target), BODY);
    testing.assertFalse($r.resumed);
}

func testAPartWithoutValidatorIsWrittenOver() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    fs.writeString(partOf($target), "junk");
    def f as Fake init fake([whole([])]);
    download($f.base + "/app.bin", $target, quick());
    def seen as list of Seen init stopFake($f);
    testing.assertFalse(maps.has($seen[0].headers, "range"));
    testing.assertEqual(fs.readBytes($target), BODY);
}

func testTheValidatorIsKeptBesideThePart() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def lastModified as string init "Sat, 12 Dec 2026 10:00:00 GMT";
    def f as Fake init fake([
        cutAt(whole(['ETag: W/"weak"', "Last-Modified: " + $lastModified]), 120)
    ]);
    try {
        download($f.base + "/app.bin", $target, quick());
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "closed");
    }
    stopFake($f);
    testing.assertEqual(fs.stat(partOf($target)).size, 120);
    def m as Meta init readMeta($target);
    testing.assertEqual($m.ifRange, $lastModified);
    testing.assertEqual($m.total, len(BODY));
    testing.assertFalse(fs.exists($target));
}

func testANewValidatorNeverMeetsTheOldBytes() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([whole(['ETag: "new"'])]);
    leavePart($target, 100, '"old"', $f.base + "/app.bin");
    fs.mkdir(metaOf($target) + ".tmp");
    try {
        download($f.base + "/app.bin", $target, quick());
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "runtime");
    }
    stopFake($f);
    testing.assertEqual(fs.stat(partOf($target)).size, 0);
}

func testAnAnswerWithoutValidatorLeavesNone() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([cutAt(whole(['ETag: W/"weak"']), 10)]);
    try {
        download($f.base + "/app.bin", $target, quick());
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "closed");
    }
    stopFake($f);
    testing.assertFalse(fs.exists(metaOf($target)));
    testing.assertEqual(partState($target, $f.base + "/app.bin", true).offset, 0);
}

func testACompletePartIsFinishedOn416() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([
        bare("416 Range Not Satisfiable", ["Content-Range: bytes */{len(BODY)}"])
    ]);
    leavePart($target, len(BODY), '"v1"', $f.base + "/app.bin");
    def r as Result init download($f.base + "/app.bin", $target, quick());
    stopFake($f);
    testing.assertEqual(fs.readBytes($target), BODY);
    testing.assertTrue($r.resumed);
}

func testAnUnsatisfiable416StartsOver() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([
        bare("416 Range Not Satisfiable", ["Content-Range: bytes */40"]),
        whole(['ETag: "v2"'])
    ]);
    leavePart($target, 100, '"v1"', $f.base + "/app.bin");
    download($f.base + "/app.bin", $target, quick());
    def seen as list of Seen init stopFake($f);
    testing.assertFalse(maps.has($seen[1].headers, "range"));
    testing.assertEqual(fs.readBytes($target), BODY);
}

/**
 * Serve a file with `httpd.serveFile` for `n` requests.
 *
 * @param srv {httpd.Server} the server
 * @param file {string} the file
 * @param n {int} the requests to answer
 * @return {list of string} the Range header of each request
 */
func serveFileTimes(srv as httpd.Server, file as string, n as int) as list of string {
    def ranges as list of string init [];
    for (def i in 0..$n) {
        def req as httpd.Request init httpd.accept($srv);
        $ranges[] = httpd.header($req, "Range");
        httpd.serveFile($req, $file);
    }
    return $ranges;
}

func testResumeAgainstHttpdServeFile() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def parts as list of bytes init [];
    for (def i in 0..700) {
        $parts[] = BODY;
    }
    def data as bytes init binary.join($parts);
    fs.writeBytes($dir + "/served.bin", $data);
    def srv as httpd.Server init httpd.listen("127.0.0.1:0", httpd.Options{etag: true});
    def file as string init $dir + "/served.bin";
    def t as task of list of string init spawn {
        return serveFileTimes($srv, $file, 2);
    };
    def url as string init "http://" + httpd.address($srv) + "/served.bin";
    def target as string init $dir + "/app.bin";
    def o as Options init quick();
    $o.progress = stopEarly;
    try {
        download($url, $target, $o);
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "stop");
    }
    def held as int init partState($target, $url, false).offset;
    testing.assertTrue($held > 0 and $held < len($data));
    $o = quick();
    $o.sha256 = encoding.toText("hex", hash.compute("sha256", $data));
    def r as Result init download($url, $target, $o);
    def ranges as list of string init task.waitTimeout($t, 30000);
    httpd.shutdown($srv);
    testing.assertEqual($ranges, ["", "bytes={$held}-"]);
    testing.assertTrue($r.resumed);
    testing.assertEqual(fs.readBytes($target), $data);
}

# --- retries and mirrors ---------------------------------------------------

func testACutBodyIsRetriedFromWhereItStopped() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([cutAt(whole(['ETag: "v1"']), 120), rest(120, 'ETag: "v1"')]);
    def o as Options init quick();
    $o.maxRetries = 1;
    def r as Result init download($f.base + "/app.bin", $target, $o);
    def seen as list of Seen init stopFake($f);
    testing.assertEqual($seen[1].headers["range"], "bytes=120-");
    testing.assertEqual(fs.readBytes($target), BODY);
    testing.assertTrue($r.resumed);
    testing.assertEqual($r.attempts, 2);
}

func testServerErrorsAreRetried() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([
        bare("503 Service Unavailable", []),
        bare("500 Internal Server Error", []),
        whole([])
    ]);
    def o as Options init quick();
    $o.maxRetries = 2;
    def r as Result init download($f.base + "/app.bin", $dir + "/app.bin", $o);
    stopFake($f);
    testing.assertEqual($r.attempts, 3);
}

func testAClosedConnectionIsRetried() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([hangUp(), whole([])]);
    def o as Options init quick();
    $o.maxRetries = 1;
    def r as Result init download($f.base + "/app.bin", $dir + "/app.bin", $o);
    stopFake($f);
    testing.assertEqual($r.attempts, 2);
}

func testRetriesRunOut() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([
        bare("503 Service Unavailable", []),
        bare("429 Too Many Requests", ["Retry-After: 0"])
    ]);
    def o as Options init quick();
    $o.maxRetries = 1;
    try {
        download($f.base + "/app.bin?token=s3cret", $dir + "/app.bin", $o);
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "status");
        def de as DownloadError init $e;
        testing.assertEqual($de.status, 429);
        testing.assertEqual($de.url, $f.base + "/app.bin");
        testing.assertFalse(strings.contains($de.message, "s3cret"));
    }
    stopFake($f);
}

func testA404IsNotRetried() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([bare("404 Not Found", [])]);
    def o as Options init quick();
    $o.maxRetries = 3;
    try {
        download($f.base + "/app.bin", $dir + "/app.bin", $o);
        missed();
    } catch (e) {
        def de as DownloadError init $e;
        testing.assertEqual([reasonOf($de), "{$de.status}"], ["status", "404"]);
    }
    testing.assertEqual(len(stopFake($f)), 1);
}

func testATimeoutPassesOn() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([stall()]);
    def o as Options init quick();
    $o.timeoutMs = 200;
    try {
        download($f.base + "/app.bin", $dir + "/app.bin", $o);
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "timeout");
    }
    stopFake($f);
}

func testATransportFailurePassesOn() {
    def lis as net.Listener init net.listen("127.0.0.1:0");
    def url as string init "http://" + net.address($lis) + "/app.bin";
    net.close($lis);
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def o as Options init quick();
    $o.maxRetries = 1;
    try {
        download($url, $dir + "/app.bin", $o);
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "net");
    }
}

func testMirrorsAreTriedInOrder() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([
        bare("404 Not Found", []),
        bare("502 Bad Gateway", []),
        bare("502 Bad Gateway", []),
        whole([])
    ]);
    def o as Options init quick();
    $o.maxRetries = 1;
    $o.mirrors = [$f.base + "/m1/app.bin", $f.base + "/m2/app.bin"];
    def r as Result init download($f.base + "/app.bin", $dir + "/app.bin", $o);
    def seen as list of Seen init stopFake($f);
    testing.assertEqual(
        [$seen[0].target, $seen[1].target, $seen[2].target, $seen[3].target],
        ["/app.bin", "/m1/app.bin", "/m1/app.bin", "/m2/app.bin"]);
    testing.assertEqual($r.url, $f.base + "/m2/app.bin");
    testing.assertEqual($r.attempts, 1);
}

func testTheLastMirrorsErrorIsThrown() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([bare("404 Not Found", []), bare("403 Forbidden", [])]);
    def o as Options init quick();
    $o.mirrors = [$f.base + "/m1/app.bin"];
    try {
        download($f.base + "/app.bin", $dir + "/app.bin", $o);
        missed();
    } catch (e) {
        def de as DownloadError init $e;
        testing.assertEqual($de.status, 403);
    }
    stopFake($f);
}

func testBackoffAndRetryAfter() {
    pause(quick(), 0, 0);
    testing.assertEqual(retryAfterMs({"retry-after": "7"}), 7000);
    testing.assertEqual(retryAfterMs({"retry-after": "Sat, 12 Dec 2026 10:00:00 GMT"}), 0);
    testing.assertEqual(retryAfterMs({}), 0);
    testing.assertTrue(transientStatus(503));
    testing.assertTrue(transientStatus(429));
    testing.assertTrue(transientStatus(408));
    testing.assertFalse(transientStatus(404));
}

# --- redirects -------------------------------------------------------------

func testRedirectsAreFollowedAndBounded() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def hop as Reply init bare("307 Temporary Redirect", ["Location: ../b/app.bin"]);
    def f as Fake init fake([$hop, whole([])]);
    def o as Options init quick();
    $o.maxRedirects = 1;
    download($f.base + "/a/app.bin", $dir + "/app.bin", $o);
    testing.assertEqual(stopFake($f)[1].target, "/b/app.bin");
    def g as Fake init fake([$hop, $hop]);
    try {
        download($g.base + "/a/app.bin", $dir + "/again.bin", $o);
        missed();
    } catch (e) {
        def de as DownloadError init $e;
        testing.assertEqual([reasonOf($de), "{$de.status}"], ["redirect", "307"]);
    }
    stopFake($g);
}

func testACrossOriginRedirectDropsTheCallersHeaders() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def hop as Reply init bare("302 Found", ["Location: http://localhost:@PORT@/x"]);
    def f as Fake init fake([$hop, whole([])]);
    def o as Options init quick();
    $o.maxRedirects = 1;
    $o.headers = {"Authorization": "Bearer t0k3n"};
    download($f.base + "/app.bin", $dir + "/app.bin", $o);
    def seen as list of Seen init stopFake($f);
    testing.assertEqual($seen[0].headers["authorization"], "Bearer t0k3n");
    testing.assertFalse(maps.has($seen[1].headers, "authorization"));
}

func testHeadersStayOnTheUrlsOrigin() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def sums as string init payloadSha() + "  app.bin\n";
    def f as Fake init fake([textReply($sums), bare("404 Not Found", []), whole([]), whole([])]);
    def other as string init strings.replace($f.base, "127.0.0.1", "localhost");
    def o as Options init quick();
    $o.headers = {"Authorization": "Bearer t0k3n"};
    $o.checksumUrl = $other + "/SHA256SUMS";
    $o.mirrors = [$other + "/app.bin"];
    download($f.base + "/app.bin", $dir + "/app.bin", $o);
    downloadWith($f.base + "/app.bin", $dir + "/again.bin", Options{headers: $o.headers});
    def seen as list of Seen init stopFake($f);
    def sent as list of bool init [];
    for (def s in $seen) {
        $sent[] = maps.has($s.headers, "authorization");
    }
    testing.assertEqual($sent, [false, true, false, true]);
}

func testBadRedirectsFail() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([
        bare("301 Moved Permanently", []),
        bare("302 Found", ["Location: ftp://example.com/x"])
    ]);
    def o as Options init quick();
    $o.maxRedirects = 2;
    for (def i in 0..2) {
        try {
            download($f.base + "/app.bin", $dir + "/app.bin", $o);
            missed();
        } catch (e) {
            testing.assertEqual(reasonOf($e), "redirect");
        }
    }
    stopFake($f);
}

func testAMalformedLocationMovesToTheNextMirror() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([
        bare("302 Found", ["Location: http://[::1/x?token=s3cret"]),
        whole([])
    ]);
    def o as Options init quick();
    $o.maxRedirects = 2;
    $o.mirrors = [$f.base + "/mirror.bin"];
    def r as Result init download($f.base + "/app.bin", $dir + "/app.bin", $o);
    stopFake($f);
    testing.assertEqual($r.url, $f.base + "/mirror.bin");
}

func testRedirectTargetsAreChecked() {
    def s as http.Stream;
    $s.status = 302;
    $s.headers = {"location": "/next?x=1"};
    testing.assertEqual(nextHop("https://a.example/x/y", $s, 0), "https://a.example/next?x=1");
    for (def bad in [
        "http://a.example/next",
        "ftp://a.example/x",
        "",
        "https://[::1/x",
        "https:///x"
    ]) {
        $s.headers = {"location": $bad};
        try {
            nextHop("https://a.example/x/y", $s, 0);
            missed();
        } catch (e) {
            testing.assertEqual(reasonOf($e), "redirect");
        }
    }
    $s.headers = {"location": "http://b.example/x"};
    testing.assertEqual(nextHop("http://a.example/", $s, 0), "http://b.example/x");
}

func testOriginsAndSafeUrls() {
    testing.assertEqual(originOf("https://Example.com/x"), "https://example.com:443");
    testing.assertEqual(originOf("http://example.com:8080/x"), "http://example.com:8080");
    testing.assertEqual(originOf("http://example.com/x"), "http://example.com:80");
    testing.assertEqual(safeUrl("https://u:p@example.com/a/b?sig=x#f"), "https://example.com/a/b");
    testing.assertEqual(safeUrl("https://example.com"), "https://example.com");
    testing.assertEqual(safeUrl("not a url"), "");
    testing.assertEqual(
        ownHeaders({"Range": "bytes=1-", "Authorization": "x"}),
        {"Range": "bytes=1-"});
}

# --- strict answers ----------------------------------------------------------

func testAWrongContentRangeFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([rest(0, 'ETag: "v1"')]);
    leavePart($target, 100, '"v1"', $f.base + "/app.bin");
    def o as Options init quick();
    $o.maxRetries = 2;
    try {
        download($f.base + "/app.bin", $target, $o);
        missed();
    } catch (e) {
        def de as DownloadError init $e;
        testing.assertEqual([reasonOf($de), "{$de.offset}"], ["range", "100"]);
    }
    testing.assertEqual(len(stopFake($f)), 1);
    testing.assertEqual(fs.stat(partOf($target)).size, 100);
}

func testA206ToAPlainRequestFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([rest(0, 'ETag: "v1"')]);
    try {
        download($f.base + "/app.bin", $dir + "/app.bin", quick());
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "range");
    }
    stopFake($f);
}

func testAShort206BodyFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def short as Reply init reply(
        "206 Partial Content",
        ["Content-Range: bytes 100-{len(BODY) - 1}/{len(BODY)}", "Transfer-Encoding: chunked"],
        encoding.encode("utf-8", "5\r\nabcde\r\n0\r\n\r\n"));
    def f as Fake init fake([$short]);
    leavePart($target, 100, '"v1"', $f.base + "/app.bin");
    try {
        download($f.base + "/app.bin", $target, quick());
        missed();
    } catch (e) {
        def de as DownloadError init $e;
        testing.assertEqual(
            [reasonOf($de), "{$de.status}", "{$de.offset}"],
            ["range", "206", "100"]);
    }
    stopFake($f);
    testing.assertEqual(fs.readBytes(partOf($target)), BODY[0..100]);
}

func testALong206BodyFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def more as bytes init binary.concat(BODY[100..], encoding.encode("utf-8", "extra"));
    def long as Reply init reply(
        "206 Partial Content",
        ["Content-Range: bytes 100-{len(BODY) - 1}/{len(BODY)}", "Content-Length: {len($more)}"],
        $more);
    def f as Fake init fake([$long]);
    leavePart($target, 100, '"v1"', $f.base + "/app.bin");
    try {
        download($f.base + "/app.bin", $target, quick());
        missed();
    } catch (e) {
        def de as DownloadError init $e;
        testing.assertEqual([reasonOf($de), "{$de.offset}"], ["range", "100"]);
    }
    stopFake($f);
    testing.assertEqual(fs.readBytes(partOf($target)), BODY[0..100]);
}

func testAStarRangeMustEndAtTheStoredSize() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def short as Reply init reply(
        "206 Partial Content",
        ["Content-Range: bytes 100-199/*", "Content-Length: 100", 'ETag: "v1"'],
        BODY[100..200]);
    def last as int init len(BODY) - 1;
    def full as Reply init reply(
        "206 Partial Content",
        ["Content-Range: bytes 100-{$last}/*", "Content-Length: {len(BODY) - 100}", 'ETag: "v1"'],
        BODY[100..]);
    def f as Fake init fake([$short, $full]);
    leavePart($target, 100, '"v1"', $f.base + "/app.bin");
    try {
        download($f.base + "/app.bin", $target, quick());
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "range");
    }
    testing.assertEqual(fs.stat(partOf($target)).size, 100);
    testing.assertFalse(fs.exists($target));
    def r as Result init download($f.base + "/app.bin", $target, quick());
    stopFake($f);
    testing.assertEqual([$r.sha256, "{$r.resumed}"], [payloadSha(), "true"]);
}

func testAStarRangeWithoutAStoredSizeFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    fs.writeBytes(partOf($target), BODY[0..100]);
    def f as Fake init fake([
        reply(
            "206 Partial Content",
            ["Content-Range: bytes 100-{len(BODY) - 1}/*", "Content-Length: {len(BODY) - 100}"],
            BODY[100..])
    ]);
    writeMeta($target, Meta{ifRange: '"v1"', total: -1, url: urlId($f.base + "/app.bin")});
    try {
        download($f.base + "/app.bin", $target, quick());
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "range");
    }
    stopFake($f);
    testing.assertEqual(fs.stat(partOf($target)).size, 100);
}

func testASizeChangeUnderTheSameValidatorFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    fs.writeBytes(partOf($target), BODY[0..100]);
    def f as Fake init fake([rest(100, 'ETag: "v1"')]);
    writeMeta($target, Meta{ifRange: '"v1"', total: 5000, url: urlId($f.base + "/app.bin")});
    try {
        download($f.base + "/app.bin", $target, quick());
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "range");
    }
    stopFake($f);
}

func testContentRangeParsing() {
    def none as http.Stream;
    def op as Opened init Opened{stream: $none, url: "http://h/x"};
    $op.stream.headers = {"content-range": "bytes 10-19/20"};
    testing.assertEqual(rangeOf($op, 10, 20), ContentRange{first: 10, last: 19, total: 20});
    testing.assertEqual(rangeOf($op, 10, -1).total, 20);
    $op.stream.headers = {"content-range": "bytes 10-19/*"};
    testing.assertEqual(rangeOf($op, 10, 20), ContentRange{first: 10, last: 19, total: -1});
    testing.assertEqual(unsatisfiedTotal({"content-range": "bytes */20"}), 20);
    testing.assertEqual(unsatisfiedTotal({"content-range": "bytes 0-1/20"}), -1);
    testing.assertEqual(unsatisfiedTotal({}), -1);
    testing.assertEqual(contentLength({"content-length": "12"}), 12);
    testing.assertEqual(contentLength({"content-length": "12, 12"}), 12);
    testing.assertEqual(contentLength({}), -1);
}

func testARepeatedContentLengthIsAccepted() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def length as string init "Content-Length: {len(BODY)}";
    def f as Fake init fake([reply("200 OK", [$length, $length], BODY)]);
    def r as Result init download($f.base + "/app.bin", $dir + "/app.bin", quick());
    stopFake($f);
    testing.assertEqual($r.sha256, payloadSha());
}

func testABadContentLengthMovesToTheNextMirror() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([
        reply("200 OK", ["Content-Length: 5", "Content-Length: 6"], BODY),
        whole([])
    ]);
    def o as Options init quick();
    $o.mirrors = [$f.base + "/m1/app.bin"];
    def r as Result init download($f.base + "/app.bin", $dir + "/app.bin", $o);
    stopFake($f);
    testing.assertEqual($r.url, $f.base + "/m1/app.bin");
}

func testAnotherUrlsPartStartsOver() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    for (def origin in ["http://h/app.bin", ""]) {
        def f as Fake init fake([whole(['ETag: "v1"'])]);
        leavePart($target, 100, '"v1"', $origin);
        if ($origin == "") {
            fs.writeString(metaOf($target), '{"ifRange":"\"v1\"","total":' + "{len(BODY)}" + '}');
        }
        def r as Result init download($f.base + "/app.bin", $target, quick());
        testing.assertFalse(maps.has(stopFake($f)[0].headers, "range"));
        testing.assertFalse($r.resumed);
        testing.assertEqual($r.sha256, payloadSha());
    }
}

func testACheckedDownloadResumesAnotherUrlsPart() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([cutAt(rest(100, 'ETag: "v1"'), 20)]);
    def url as string init $f.base + "/app.bin";
    leavePart($target, 100, '"v1"', "http://h/app.bin");
    def o as Options init quick();
    $o.sha256 = payloadSha();
    try {
        download($url, $target, $o);
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "closed");
    }
    testing.assertEqual(stopFake($f)[0].headers["range"], "bytes=100-");
    # Bytes of two URLs: neither may continue them unchecked.
    testing.assertEqual(partState($target, $url, true).offset, 120);
    testing.assertEqual(partState($target, $url, false).offset, 0);
    testing.assertEqual(partState($target, "http://h/app.bin", false).offset, 0);
}

func testTheValidatorFileHoldsNoUrl() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([cutAt(whole(['ETag: "v1"']), 10)]);
    try {
        download($f.base + "/app.bin?token=s3cret", $target, quick());
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "closed");
    }
    stopFake($f);
    def meta as string init fs.readString(metaOf($target));
    testing.assertFalse(strings.contains($meta, "s3cret"));
    testing.assertFalse(strings.contains($meta, "app.bin"));
}

func testMalformedContentRangesFail() {
    def none as http.Stream;
    def op as Opened init Opened{stream: $none, url: "http://h/x"};
    for (def bad in [
        "bytes 10-18/20",
        "bytes 0-19/20",
        "items 10-19/20",
        "bytes 10-19/20, 30-39/40",
        "bytes 10-15/*",
        ""
    ]) {
        $op.stream.headers = {"content-range": $bad};
        try {
            rangeOf($op, 10, 20);
            missed();
        } catch (e) {
            testing.assertEqual(reasonOf($e), "range");
        }
    }
    $op.stream.headers = {"content-range": "bytes 10-19/*"};
    try {
        rangeOf($op, 10, -1);
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "range");
    }
}

func testAMalformedValidatorFileFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    fs.writeString(partOf($target), "x");
    for (def text in [
        '{',
        '{"ifRange":1,"total":2}',
        '{"ifRange":"a","total":2,"x":1}',
        '{"ifRange":"a","total":2,"url":3}',
        "[]"
    ]) {
        fs.writeString(metaOf($target), $text);
        try {
            download("http://127.0.0.1:9/app.bin", $target, quick());
            missed();
        } catch (e) {
            testing.assertEqual(reasonOf($e), "state");
        }
    }
}

# --- caps ------------------------------------------------------------------

func testAFileTooLargeForItsSignatureFailsEarly() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def huge as Reply init reply("200 OK", ["Content-Length: {SIGNED_MAX_BYTES + 1}"], BODY);
    # A plain signature caps the file; a prehashed one does not.
    for (def sig in [SIG_MINISIGN, SIG_HASHED]) {
        def f as Fake init fake([textReply($sig), $huge]);
        leavePart($target, 100, '"v1"', $f.base + "/app.bin");
        def o as Options init quick();
        $o.signatureUrl = $f.base + "/app.bin.minisig";
        $o.publicKey = KEY_FILE;
        def kind as string init "";
        try {
            download($f.base + "/app.bin", $target, $o);
            missed();
        } catch (e) {
            $kind = $e.kind;
        }
        stopFake($f);
        if ($sig == SIG_HASHED) {
            testing.assertEqual($kind, "closed");
        } else {
            testing.assertEqual($kind, "limit");
            testing.assertFalse(fs.exists(partOf($target)));
            testing.assertFalse(fs.exists(metaOf($target)));
        }
    }
}

func testADeclaredSizeOverTheCapFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([whole(['ETag: "v1"'])]);
    def o as Options init quick();
    $o.maxBytes = 100;
    $o.maxRetries = 2;
    try {
        download($f.base + "/app.bin", $target, $o);
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "limit");
    }
    testing.assertEqual(len(stopFake($f)), 1);
    testing.assertFalse(fs.exists(partOf($target)));
    testing.assertFalse(fs.exists(metaOf($target)));
}

func testAnUndeclaredSizeOverTheCapFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([reply("200 OK", [], BODY)]);
    def o as Options init quick();
    $o.maxBytes = 100;
    try {
        download($f.base + "/app.bin", $dir + "/app.bin", $o);
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "limit");
    }
    stopFake($f);
}

func testAResumedRangeOverTheCapFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([rest(100, 'ETag: "v1"')]);
    leavePart($target, 100, '"v1"', $f.base + "/app.bin");
    def o as Options init quick();
    $o.maxBytes = 200;
    try {
        download($f.base + "/app.bin", $target, $o);
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "limit");
    }
    stopFake($f);
    testing.assertEqual(fs.stat(partOf($target)).size, 100);
}

# --- checksums ---------------------------------------------------------------

func testAGivenSha256IsChecked() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([whole(['ETag: "v1"']), whole(['ETag: "v1"'])]);
    def o as Options init quick();
    $o.sha256 = strings.upper(payloadSha());
    testing.assertEqual(download($f.base + "/app.bin", $target, $o).sha256, payloadSha());
    $o.sha256 = strings.replicate("0", 64);
    def bad as string init $dir + "/bad.bin";
    try {
        download($f.base + "/app.bin", $bad, $o);
        missed();
    } catch (e) {
        def de as DownloadError init $e;
        testing.assertEqual([reasonOf($de), "{$de.offset}"], ["checksum", "{len(BODY)}"]);
    }
    stopFake($f);
    testing.assertFalse(fs.exists($bad));
    testing.assertFalse(fs.exists(partOf($bad)));
    testing.assertFalse(fs.exists(metaOf($bad)));
}

func testAChecksumMismatchMovesToTheNextMirror() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def corrupt as bytes init binary.concat(BODY[0..10], BODY[0..len(BODY) - 10]);
    def f as Fake init fake([
        reply("200 OK", ['ETag: "v1"', "Content-Length: {len($corrupt)}"], $corrupt),
        whole([])
    ]);
    def o as Options init quick();
    $o.sha256 = payloadSha();
    $o.mirrors = [$f.base + "/m1/app.bin"];
    def r as Result init download($f.base + "/app.bin", $dir + "/app.bin", $o);
    def seen as list of Seen init stopFake($f);
    testing.assertFalse(maps.has($seen[1].headers, "range"));
    testing.assertEqual($r.url, $f.base + "/m1/app.bin");
    testing.assertEqual(fs.readBytes($dir + "/app.bin"), BODY);
}

func testAChecksumFileIsFetchedFirst() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([textReply(SUMS), whole([])]);
    def o as Options init quick();
    $o.checksumUrl = $f.base + "/SHA256SUMS";
    $o.headers = {"X-Token": "t0k3n"};
    def r as Result init download($f.base + "/files/app.bin", $dir + "/app.bin", $o);
    def seen as list of Seen init stopFake($f);
    testing.assertEqual([$seen[0].target, $seen[1].target], ["/SHA256SUMS", "/files/app.bin"]);
    testing.assertEqual($seen[0].headers["x-token"], "t0k3n");
    testing.assertEqual($r.sha256, payloadSha());
}

func testAChecksumFileEntryCanBeNamed() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([textReply(SUMS)]);
    def o as Options init quick();
    $o.checksumUrl = $f.base + "/SHA256SUMS";
    $o.checksumName = "other.bin";
    $o.sha256 = payloadSha();
    try {
        download($f.base + "/files/app.bin", $dir + "/app.bin", $o);
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "checksum");
    }
    stopFake($f);
}

func testAChecksumFileWithoutTheEntryFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([textReply(SUMS)]);
    def o as Options init quick();
    $o.checksumUrl = $f.base + "/SHA256SUMS?sig=x";
    try {
        download($f.base + "/files/missing.bin", $dir + "/app.bin", $o);
        missed();
    } catch (e) {
        def de as DownloadError init $e;
        testing.assertEqual([reasonOf($de), $de.url], ["checksum-file", $f.base + "/SHA256SUMS"]);
    }
    stopFake($f);
}

func testAChecksumFileOverItsCapFails() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([textReply(strings.replicate("x", CHECKSUM_MAX_BYTES + 1))]);
    def o as Options init quick();
    $o.checksumUrl = $f.base + "/SHA256SUMS";
    try {
        download($f.base + "/app.bin", $dir + "/app.bin", $o);
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "limit");
    }
    stopFake($f);
}

func testChecksumForReadsTheFormats() {
    def sha as string init payloadSha();
    def up as string init strings.upper($sha);
    testing.assertEqual(checksumFor($sha + "  app.bin\n", "app.bin"), $sha);
    testing.assertEqual(checksumFor($up + " *app.bin", "app.bin"), $sha);
    testing.assertEqual(checksumFor($sha + "  ./app.bin\r\n", "app.bin"), $sha);
    testing.assertEqual(checksumFor("SHA256 (app.bin) = " + $sha + "\n", "app.bin"), $sha);
    testing.assertEqual(
        checksumFor("MD5 (app.bin) = 00\nSHA256 (app.bin) = " + $sha, "app.bin"),
        $sha);
    testing.assertEqual(checksumFor($sha + "\n", "anything"), $sha);
    testing.assertEqual(checksumFor("\\" + $sha + '  a\\b', "a\\b"), $sha);
    testing.assertEqual(checksumFor($sha + "  app.bin\n" + $sha + "  app.bin\n", "app.bin"), $sha);
    testing.assertEqual(checksumFor(SUMS, "app.bin"), $sha);
}

func testALongEscapedNameIsReadInLinearTime() {
    def name as string init strings.replicate("é", 400000) + "\\\\n";
    def line as string init "\\" + strings.replicate("a", 64) + "  " + $name;
    def found as task of string init spawn {
        task.setAllocBudget(100000000);
        return checksumFor($line + "\n", strings.replicate("é", 400000) + "\\n");
    };
    testing.assertEqual(task.wait($found), strings.replicate("a", 64));
}

func testChecksumForIsStrict() {
    def sha as string init payloadSha();
    def other as string init strings.replicate("a", 64);
    def bad as list of string init [
        "",
        $sha + "  app.bin\n\n",
        $sha + "app.bin",
        $sha[0..63] + "  app.bin",
        "# comment\n" + $sha + "  app.bin",
        "SHA256 (app.bin) = abc",
        "\\" + $sha + '  a\tb',
        $sha + "  app.bin\n" + $other + "  app.bin",
        $other + "  other.bin"
    ];
    for (def text in $bad) {
        try {
            checksumFor($text, "app.bin");
            missed();
        } catch (e) {
            testing.assertEqual(reasonOf($e), "checksum-file");
        }
    }
    try {
        checksumFor($sha, "");
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "input");
    }
}

func testFileSha256() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    fs.writeBytes($dir + "/x", BODY);
    testing.assertEqual(fileSha256($dir + "/x"), payloadSha());
}

# --- signatures --------------------------------------------------------------

func testVerifySignatureReadsEveryForm() {
    def raw as bytes init encoding.fromText("base64", SIG_RAW);
    testing.assertTrue(verifySignature(BODY, $raw, KEY_HEX));
    testing.assertTrue(verifySignature(BODY, $raw, KEY_FILE));
    testing.assertTrue(verifySignature(BODY, sigBytes(SIG_RAW), KEY_HEX));
    testing.assertTrue(verifySignature(BODY, sigBytes(SIG_SIGNIFY), KEY_FILE));
    testing.assertTrue(verifySignature(BODY, sigBytes(SIG_MINISIGN), KEY_FILE));
    testing.assertTrue(verifySignature(BODY, sigBytes(SIG_HASHED), KEY_FILE));
    testing.assertTrue(verifySignature(
        BODY,
        sigBytes(SIG_HASHED),
        strings.split(KEY_FILE, "\n")[1]));
    testing.assertTrue(verifySignature(BODY, sigBytes(SIG_HASHED), KEY_HEX));
}

func testVerifySignatureRefusesWhatDoesNotVerify() {
    def tampered as bytes init binary.concat(BODY, encoding.encode("utf-8", "!"));
    for (def sig in [SIG_SIGNIFY, SIG_MINISIGN, SIG_HASHED]) {
        testing.assertFalse(verifySignature($tampered, sigBytes($sig), KEY_FILE));
    }
    testing.assertFalse(verifySignature(BODY, sigBytes(SIG_OTHER), KEY_FILE));
    testing.assertFalse(verifySignature(BODY, sigBytes(SIG_HASHED), OTHER_HEX));
    testing.assertTrue(verifySignature(BODY, sigBytes(SIG_OTHER), OTHER_KEY));
    def lines as list of string init strings.split(SIG_HASHED, "\n");
    $lines[2] = $lines[2] + " (edited)";
    testing.assertFalse(verifySignature(BODY, sigBytes(strings.join($lines, "\n")), KEY_FILE));
    def k as Key init keyOf(KEY_FILE);
    def s as Signature init signatureOf(sigBytes(SIG_OTHER), "");
    testing.assertContains(
        problemWith($s, $k, hash.compute("blake2b-512", BODY)),
        "not by the given key");
}

func testMalformedSignaturesAndKeys() {
    def lines as list of string init strings.split(SIG_MINISIGN, "\n");
    def badSigs as list of string init [
        "hello",
        "untrusted comment: x\n!!!\n",
        "untrusted comment: x\n" + SIG_RAW + "\n",
        "comment: x\n" + $lines[1] + "\n",
        $lines[0] + "\n" + $lines[1] + "\ncomment: x\n" + $lines[3] + "\n",
        $lines[0] + "\n" + $lines[1] + "\n" + $lines[2] + "\n" + KEY_HEX + "\n",
        "a\nb\nc\n"
    ];
    for (def text in $badSigs) {
        try {
            verifySignature(BODY, sigBytes($text), KEY_FILE);
            missed();
        } catch (e) {
            testing.assertEqual(reasonOf($e), "signature");
        }
    }
    try {
        verifySignature(BODY, encoding.fromText("hex", "ff00ff"), KEY_FILE);
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "signature");
    }
    for (def key in ["", "abc", KEY_HEX + "00", "comment\n" + KEY_HEX, SIG_RAW, "a\nb\nc"]) {
        try {
            verifySignature(BODY, sigBytes(SIG_HASHED), $key);
            missed();
        } catch (e) {
            testing.assertEqual(reasonOf($e), "input");
        }
    }
}

func testASignatureOverTheFileIsChecked() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    for (def sig in [SIG_SIGNIFY, SIG_MINISIGN, SIG_HASHED]) {
        def f as Fake init fake([textReply($sig), whole([])]);
        def o as Options init quick();
        $o.signatureUrl = $f.base + "/app.bin.sig";
        $o.publicKey = KEY_FILE;
        def target as string init $dir + "/" + uuid.v4();
        download($f.base + "/app.bin", $target, $o);
        def seen as list of Seen init stopFake($f);
        testing.assertEqual($seen[0].target, "/app.bin.sig");
        testing.assertEqual(fs.readBytes($target), BODY);
    }
}

func testAFileFailingItsSignatureIsDeleted() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([textReply(SIG_OTHER), whole(['ETag: "v1"'])]);
    def o as Options init quick();
    $o.signatureUrl = $f.base + "/app.bin.minisig";
    $o.publicKey = KEY_FILE;
    try {
        download($f.base + "/app.bin", $target, $o);
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "signature");
    }
    stopFake($f);
    testing.assertFalse(fs.exists($target));
    testing.assertFalse(fs.exists(partOf($target)));
    testing.assertFalse(fs.exists(metaOf($target)));
}

func testAMalformedSignatureFailsBeforeTheDownload() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([textReply("not a signature")]);
    def o as Options init quick();
    $o.signatureUrl = $f.base + "/app.bin.sig";
    $o.publicKey = KEY_HEX;
    try {
        download($f.base + "/app.bin", $dir + "/app.bin", $o);
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "signature");
    }
    testing.assertEqual(len(stopFake($f)), 1);
}

func testASignedChecksumFileIsChecked() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([textReply(SUMS), textReply(SIG_SUMS), whole([])]);
    def o as Options init quick();
    $o.checksumUrl = $f.base + "/SHA256SUMS";
    $o.signatureUrl = $f.base + "/SHA256SUMS.minisig";
    $o.publicKey = KEY_FILE;
    def r as Result init download($f.base + "/app.bin", $dir + "/app.bin", $o);
    stopFake($f);
    testing.assertEqual($r.sha256, payloadSha());
    def g as Fake init fake([textReply(SUMS + "\n"), textReply(SIG_SUMS)]);
    $o.checksumUrl = $g.base + "/SHA256SUMS";
    $o.signatureUrl = $g.base + "/SHA256SUMS.minisig";
    try {
        download($g.base + "/app.bin", $dir + "/second.bin", $o);
        missed();
    } catch (e) {
        def de as DownloadError init $e;
        testing.assertEqual(
            [reasonOf($de), $de.url],
            ["signature", $g.base + "/SHA256SUMS.minisig"]);
    }
    testing.assertEqual(len(stopFake($g)), 2);
}

func testAFileSignatureIsCheckedOnDisk() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    fs.writeBytes($dir + "/x", BODY);
    testing.assertEqual(fileProblem($dir + "/x", sigBytes(SIG_MINISIGN), keyOf(KEY_FILE), ""), "");
    testing.assertEqual(fileProblem($dir + "/x", sigBytes(SIG_HASHED), keyOf(KEY_FILE), ""), "");
    testing.assertEqual(fileProblem($dir + "/x", sigBytes(SIG_OTHER), keyOf(OTHER_KEY), ""), "");
    testing.assertTrue(SIGNED_MAX_BYTES > len(BODY));
}

# --- input, progress and the rest --------------------------------------------

func testInputIsCheckedBeforeAnythingIsSent() {
    def ok as string init "http://127.0.0.1:9/app.bin";
    refusedInput("ftp://example.com/app.bin", quick());
    refusedInput("example.com/app.bin", quick());
    refusedInput("http:///app.bin", quick());
    refusedInput("http://[::1/app.bin", quick());
    refusedInput("http://127.0.0.1:99999/app.bin", quick());
    def bad as Options init quick();
    $bad.mirrors = ["http://127.0.0.1:x/app.bin"];
    refusedInput("http://127.0.0.1:9/app.bin", $bad);
    def named as Options init quick();
    $named.checksumUrl = "http://127.0.0.1:9/SUMS";
    refusedInput("http://127.0.0.1:9/a%zz", $named);
    def o as Options init quick();
    $o.mirrors = ["file:///etc/passwd"];
    refusedInput($ok, $o);
    def negatives as list of Options init [quick(), quick(), quick(), quick(), quick()];
    $negatives[0].maxBytes = -1;
    $negatives[1].timeoutMs = -1;
    $negatives[2].maxRedirects = -1;
    $negatives[3].maxRetries = -1;
    $negatives[4].backoffMs = -1;
    for (def n in $negatives) {
        refusedInput($ok, $n);
    }
    def h as Options init quick();
    $h.headers = {"range": "bytes=0-"};
    refusedInput($ok, $h);
    def s as Options init quick();
    $s.sha256 = "abc";
    refusedInput($ok, $s);
    def c as Options init quick();
    $c.checksumName = "app.bin";
    refusedInput($ok, $c);
    $c.checksumUrl = "http://127.0.0.1:9/SUMS";
    $c.checksumName = "a\nb";
    refusedInput($ok, $c);
    def g as Options init quick();
    $g.signatureUrl = "http://127.0.0.1:9/app.bin.sig";
    refusedInput($ok, $g);
    $g.publicKey = "not a key";
    refusedInput($ok, $g);
    $g.signatureUrl = "";
    $g.publicKey = KEY_HEX;
    refusedInput($ok, $g);
    def k as Options init quick();
    $k.checksumUrl = "http://127.0.0.1:9/SUMS";
    refusedInput("http://127.0.0.1:9/", $k);
    try {
        download($ok, "", quick());
        missed();
    } catch (e) {
        testing.assertEqual(reasonOf($e), "input");
    }
}

func testProgressIsReported() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    defer discardLog();
    def f as Fake init fake([whole([])]);
    def o as Options init quick();
    $o.progress = noteProgress;
    download($f.base + "/app.bin", $dir + "/app.bin", $o);
    stopFake($f);
    def lines as list of string init strings.split(
        strings.trimSuffix(fs.readString(PROGRESS_LOG), "\n"),
        "\n");
    testing.assertEqual($lines[len($lines) - 1], "{len(BODY)}/{len(BODY)}/1");
}

func testAThrowFromProgressStopsAndKeepsThePart() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    def f as Fake init fake([whole(['ETag: "v1"'])]);
    def o as Options init quick();
    $o.progress = stopEarly;
    $o.maxRetries = 2;
    try {
        download($f.base + "/app.bin", $target, $o);
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "stop");
    }
    stopFake($f);
    testing.assertTrue(partState($target, $f.base + "/app.bin", false).offset > 0);
}

func testAGenericThrowFromProgressPassesOnUnchanged() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    for (def callback in [throwNet, throwTimeout]) {
        discard($target);
        def f as Fake init fake([whole(['ETag: "v1"'])]);
        def o as Options init quick();
        $o.progress = $callback;
        $o.maxRetries = 2;
        $o.mirrors = [$f.base + "/mirror.bin"];
        try {
            download($f.base + "/app.bin", $target, $o);
            missed();
        } catch (e) {
            testing.assertEqual($e.message, "from the callback at {len(BODY)}");
        }
        testing.assertEqual(len(stopFake($f)), 1);
    }
}

func testDiscardRemovesThePart() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def target as string init $dir + "/app.bin";
    leavePart($target, 10, '"v1"', "http://h/app.bin");
    fs.writeString($target, "kept");
    discard($target);
    discard($target);
    testing.assertFalse(fs.exists(partOf($target)));
    testing.assertFalse(fs.exists(metaOf($target)));
    testing.assertEqual(fs.readString($target), "kept");
}

func testPathHelpers() {
    testing.assertEqual(dirOf("a/b/c"), "a/b");
    testing.assertEqual(dirOf("c"), ".");
    testing.assertEqual(dirOf("/c"), "/");
    testing.assertEqual(nameOf("http://h/a/b%20c.bin?x=1"), "b c.bin");
    testing.assertEqual(validatorOf({"etag": '"a"', "last-modified": "x"}), '"a"');
    testing.assertEqual(validatorOf({"etag": 'W/"a"', "last-modified": "x"}), "x");
    testing.assertEqual(validatorOf({}), "");
}
