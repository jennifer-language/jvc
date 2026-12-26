# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
#
# White-box tests for deadline.j: whole-call limits on child processes and
# HTTP requests. Run with:
#
#     jennifer test src/deadline_test.j
#
# Hermetic: the servers listen on 127.0.0.1.

use testing;
use net;
use time;
use strings;
use encoding;
use binary;
use convert;

# dripServer answers one request with a 200 whose 20-byte body arrives one byte
# every 300 ms: each read is quick, the whole response takes 6 s.
func dripServer(l as net.Listener) {
    def c as net.Conn init net.accept($l);
    net.readBytes($c, 65536);
    net.writeBytes(
        $c,
        encoding.encode(
            "utf-8",
            "HTTP/1.1 200 OK\r\nContent-Length: 20\r\nConnection: close\r\n\r\n"));
    for (def i in 0..20) {
        time.sleep(time.fromMilliseconds(300));
        try {
            net.writeBytes($c, encoding.encode("utf-8", "x"));
        } catch (err) {
            return $i;
        }
    }
    net.close($c);
    return 20;
}

func testADrippedBodyIsCutAtTheWholeRequestLimit() {
    def l as net.Listener init net.listen("127.0.0.1:0");
    def t as task of int init spawn {
        return dripServer($l);
    };
    def url as string init "http://" + net.address($l) + "/slow";
    def started as int init time.unixMilliseconds(time.now());
    def kind as string init "";
    try {
        get($url, {}, 1);
    } catch (err) {
        $kind = $err.kind;
        testing.assertContains($err.message, "GET " + $url);
        testing.assertContains($err.message, "within 1 s");
    }
    def took as int init time.unixMilliseconds(time.now()) - $started;
    testing.assertEqual($kind, "timeout");
    testing.assertTrue($took < 4000);
    task.wait($t);
    net.close($l);
}

func testTheBytesAndPostFormsAreCutToo() {
    def l as net.Listener init net.listen("127.0.0.1:0");
    def t as task of int init spawn {
        return dripServer($l);
    };
    def url as string init "http://" + net.address($l) + "/x.tar.gz";
    def kind as string init "";
    try {
        getBytes($url, {}, 1);
    } catch (err) {
        $kind = $err.kind;
    }
    testing.assertEqual($kind, "timeout");
    task.wait($t);
    def u as task of int init spawn {
        return dripServer($l);
    };
    $kind = "";
    try {
        post($url, "application/json", '{}', {}, 1);
    } catch (err) {
        $kind = $err.kind;
        testing.assertContains($err.message, "POST ");
    }
    testing.assertEqual($kind, "timeout");
    task.wait($u);
    net.close($l);
}

func testARequestInsideTheLimitIsAnswered() {
    def l as net.Listener init net.listen("127.0.0.1:0");
    def t as task of null init spawn {
        def c as net.Conn init net.accept($l);
        net.readBytes($c, 65536);
        net.writeBytes(
            $c,
            encoding.encode(
                "utf-8",
                "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"));
        net.close($c);
        return null;
    };
    def resp as http.Response init get("http://" + net.address($l) + "/", {}, 5);
    testing.assertEqual($resp.status, 200);
    testing.assertEqual($resp.body, "ok");
    task.wait($t);
    net.close($l);
}

# An error the request raises itself keeps its kind: a refused connection is
# not reported as the limit.
func testTheRequestsOwnErrorPassesThrough() {
    def l as net.Listener init net.listen("127.0.0.1:0");
    def url as string init "http://" + net.address($l) + "/";
    net.close($l);
    def kind as string init "";
    try {
        get($url, {}, 5);
    } catch (err) {
        $kind = $err.kind;
    }
    testing.assertFalse($kind == "");
    testing.assertFalse($kind == "timeout");
}

func testAChildPastItsLimitIsStoppedWithItsGroup() {
    def started as int init time.unixMilliseconds(time.now());
    def r as Run init runBytesWithin(["sh", "-c", "sleep 60 & sleep 60; echo late"], 1);
    testing.assertTrue($r.stopped);
    testing.assertTrue(time.unixMilliseconds(time.now()) - $started < KILL_AFTER_SECONDS * 1000);
    testing.assertFalse(strings.contains(encoding.decode("utf-8", $r.result.stdout), "late"));
    def quick as Run init runBytesWithin(["sh", "-c", "echo done; exit 3"], 5);
    testing.assertFalse($quick.stopped);
    testing.assertEqual($quick.result.exitCode, 3);
    testing.assertEqual(encoding.decode("utf-8", $quick.result.stdout), "done\n");
}

# bigServer answers one request with a 200 whose body is `size` bytes, sent
# as far as the client reads it.
func bigServer(l as net.Listener, size as int) {
    def c as net.Conn init net.accept($l);
    net.readBytes($c, 65536);
    try {
        net.writeBytes(
            $c,
            encoding.encode(
                "utf-8",
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " +
                    convert.toString($size) + "\r\nConnection: close\r\n\r\n"));
        net.writeBytes($c, binary.make($size, 32));
    } catch (err) {
        net.close($c);
        return false;
    }
    net.close($c);
    return true;
}

# A metadata reply past METADATA_MAX_BYTES is kind "limit", for GET and POST;
# an archive download of the same size is read.
func testAMetadataReplyPastFourMiBIsALimit() {
    def l as net.Listener init net.listen("127.0.0.1:0");
    def url as string init "http://" + net.address($l) + "/v1/decks/@a/b";
    def size as int init 4194305;
    def t as task of bool init spawn {
        return bigServer($l, $size);
    };
    def kind as string init "";
    try {
        get($url, {}, 30);
    } catch (err) {
        $kind = $err.kind;
    }
    testing.assertEqual($kind, "limit");
    task.wait($t);
    def u as task of bool init spawn {
        return bigServer($l, $size);
    };
    $kind = "";
    try {
        post($url, "application/json", '{}', {}, 30);
    } catch (err) {
        $kind = $err.kind;
    }
    testing.assertEqual($kind, "limit");
    task.wait($u);
    def w as task of bool init spawn {
        return bigServer($l, $size);
    };
    def resp as http.BytesResponse init getBytes($url, {}, 30);
    testing.assertEqual(len($resp.body), $size);
    task.wait($w);
    def x as task of bool init spawn {
        return bigServer($l, 4194304);
    };
    testing.assertEqual(len(get($url, {}, 30).body), 4194304);
    task.wait($x);
    net.close($l);
}
