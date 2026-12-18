#!/usr/bin/env -S jennifer run
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * Interrupt a download and resume it, against a local server:
 * jennifer run examples/resume.j
 *
 * An `httpd` server on a loopback port serves a 1 MiB file with ETags. The
 * first download stops itself from its progress callback after the first
 * piece; the second resumes the part file with `Range` and `If-Range`, checks
 * the sha256 and renames the file into place. Runs offline, in a temporary
 * directory.
 */
use crypto;
use encoding;
use fs;
use hash;
use httpd;
use io;
use task;

import "../src/download.j" as download;

/**
 * Serve one file for `n` requests.
 *
 * @param srvArg {httpd.Server} the server
 * @param fileArg {string} the file
 * @param n {int} the requests
 */
func serve(srvArg as httpd.Server, fileArg as string, n as int) {
    for (def i in 0..$n) {
        def req as httpd.Request init httpd.accept($srvArg);
        httpd.serveFile($req, $fileArg);
    }
}

/**
 * Stop a download after its first piece.
 *
 * @param p {download.Progress} the state
 */
func interrupt(p as download.Progress) {
    io.printf("received %d of %d bytes, interrupting\n", $p.received, $p.total);
    throw Error{kind: "interrupted", message: "stopped by the example"};
}

def dir as string init fs.makeTempDir();
def data as bytes init crypto.randBytes(1048576);
fs.writeBytes($dir + "/served.bin", $data);
def srv as httpd.Server init httpd.listenWith("127.0.0.1:0", httpd.Options{etag: true});
def file as string init $dir + "/served.bin";
def t as task of null init spawn {
    serve($srv, $file, 2);
};
def url as string init "http://" + httpd.address($srv) + "/served.bin";
def target as string init $dir + "/copy.bin";

def o as download.Options init download.defaultOptions();
$o.progress = interrupt;
try {
    download.downloadWith($url, $target, $o);
} catch (e) {
    io.printf("first call: %s\n", $e.message);
}

def again as download.Options init download.defaultOptions();
$again.sha256 = encoding.toText("hex", hash.compute("sha256", $data));
def r as download.Result init download.downloadWith($url, $target, $again);
io.printf("second call: %d bytes, resumed %t, sha256 %s\n", $r.bytes, $r.resumed, $r.sha256[0..16]);
io.printf("identical: %t\n", fs.readBytes($target) == $data);

task.wait($t);
httpd.shutdown($srv);
fs.removeAll($dir);
