# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * Wall-clock limits for the two kinds of call that wait on something outside
 * jvc: a child process (git, the gate's lint and overlay runs) and an HTTP
 * request.
 *
 * The limits the libraries apply on their own are idle limits: the `http`
 * module's timeout bounds each read, so a server that drips one byte a second
 * keeps a request alive for as long as it likes, and `os.runBytes` waits for a
 * child however long it takes. These helpers bound the whole call.
 *
 * | Call | Past the limit |
 * | --- | --- |
 * | `runBytesWithin` | the child's process group gets TERM, then KILL `KILL_AFTER_SECONDS` later; the result says `stopped` |
 * | `get`, `post`, `getBytes` | the request's task is cancelled (its socket closed); throws kind "timeout" |
 *
 * `get` and `post` are metadata requests: their response body is capped at
 * `METADATA_MAX_BYTES`.
 * @module deadline
 * @example
 * import "./deadline.j" as deadline;
 * def resp as http.Response init deadline.get($url, {}, deadline.METADATA_SECONDS);
 */

use os;
use task;
use convert;
use encoding;
import "http.j" as http;

/** The limit for a metadata or authentication request, in seconds. */
export def const METADATA_SECONDS as int init 120;

/**
 * The response-body cap of a metadata request (`get`, `post`): 4 MiB. Past it
 * the `http` module throws kind "limit". An archive download (`getBytes`)
 * keeps the module's 64 MiB default.
 */
export def const METADATA_MAX_BYTES as int init 4194304;

/** The limit for an archive download, in seconds. */
export def const ARCHIVE_SECONDS as int init 600;

/** How long a child stopped at its limit has, after its TERM, before KILL. */
export def const KILL_AFTER_SECONDS as int init 10;

/**
 * One child process run under a limit.
 * @field result {os.BytesResult} what it printed and its exit status (both
 *     streams as far as they got when it was stopped)
 * @field stopped {bool} true when the limit ended the run
 */
export def struct Run {
    result as os.BytesResult,
    stopped as bool
};

/**
 * Run a command to completion within `seconds` (none at 0). The command leads
 * a process group of its own, so what it started goes with it: past the limit
 * the group is sent TERM and, `KILL_AFTER_SECONDS` later if any of it is still
 * running, KILL. Needs no `timeout` command, so a host without coreutils is
 * bounded too.
 * @param argv {list of string} the command and its arguments
 * @param seconds {int} the limit, 0 for none
 * @return {Run} the result, and whether the limit ended the run
 * @throws {Error} as `os.spawnWith` does for a command that cannot be started
 */
export func runBytesWithin(argv as list of string, seconds as int) as Run {
    def p as os.Process init os.spawnWith($argv, os.SpawnOptions{group: true});
    if ($seconds <= 0) {
        def whole as os.BytesResult init os.waitBytes($p);
        os.release($p);
        return Run{result: $whole, stopped: false};
    }
    def stopped as bool init false;
    def r as os.BytesResult init os.BytesResult{
        exitCode: 0,
        stdout: encoding.encode("utf-8", ""),
        stderr: encoding.encode("utf-8", ""),
        truncated: false
    };
    try {
        $r = os.waitBytesTimeout($p, $seconds * 1000);
    } catch (err) {
        if (not ($err.kind == "timeout")) {
            throw $err;
        }
        $stopped = true;
    }
    if ($stopped) {
        os.signal($p, "term");
        try {
            $r = os.waitBytesTimeout($p, KILL_AFTER_SECONDS * 1000);
        } catch (late) {
            if (not ($late.kind == "timeout")) {
                throw $late;
            }
            os.signal($p, "kill");
            $r = os.waitBytes($p);
        }
    }
    os.release($p);
    return Run{result: $r, stopped: $stopped};
}

/**
 * The error for a request the limit ended.
 * @param method {string} the request method
 * @param url {string} the request URL
 * @param seconds {int} the limit
 * @return {Error} kind "timeout"
 */
export func expired(method as string, url as string, seconds as int) as Error {
    return Error{
        kind: "timeout",
        message: $method + " " + $url + " did not finish within " +
            convert.toString($seconds) + " s",
        file: "",
        line: 0,
        col: 0
    };
}

# metadataOptions is the http.Options of a metadata request: the module's
# defaults with the body capped at METADATA_MAX_BYTES.
func metadataOptions() {
    def o as http.Options init http.defaultOptions();
    $o.maxBytes = METADATA_MAX_BYTES;
    return $o;
}

/**
 * `http.get` bounded by a wall-clock limit for the whole request, with the
 * body capped at `METADATA_MAX_BYTES`.
 * @param url {string} the absolute request URL
 * @param headers {map of string to string} request headers
 * @param seconds {int} the limit
 * @return {http.Response} the response
 * @throws {Error} kind "timeout" past the limit (`expired`), kind "limit" past
 *     the body cap; otherwise as `http.get`
 */
export func get(
    url as string,
    headers as map of string to string,
    seconds as int) as http.Response {
    def t as task of http.Response init spawn {
        return http.send("GET", $url, $headers, "", metadataOptions());
    };
    try {
        return task.waitTimeout($t, $seconds * 1000);
    } catch (err) {
        # A body error re-raised by the wait keeps its own kind, "timeout" too.
        if (not ($err.kind == "timeout") or task.poll($t)) {
            throw $err;
        }
    }
    task.cancel($t);
    task.discard($t);
    throw expired("GET", $url, $seconds);
}

/**
 * `http.post` bounded by a wall-clock limit for the whole request, with the
 * response body capped at `METADATA_MAX_BYTES`.
 * @param url {string} the absolute request URL
 * @param contentType {string} the Content-Type header value
 * @param body {string} the request body
 * @param headers {map of string to string} extra request headers
 * @param seconds {int} the limit
 * @return {http.Response} the response
 * @throws {Error} kind "timeout" past the limit (`expired`), kind "limit" past
 *     the body cap; otherwise as `http.post`
 */
export func post(
    url as string,
    contentType as string,
    body as string,
    headers as map of string to string,
    seconds as int) as http.Response {
    def h as map of string to string init $headers;
    $h["Content-Type"] = $contentType;
    def t as task of http.Response init spawn {
        return http.send("POST", $url, $h, $body, metadataOptions());
    };
    try {
        return task.waitTimeout($t, $seconds * 1000);
    } catch (err) {
        if (not ($err.kind == "timeout") or task.poll($t)) {
            throw $err;
        }
    }
    task.cancel($t);
    task.discard($t);
    throw expired("POST", $url, $seconds);
}

/**
 * `http.getBytes` bounded by a wall-clock limit for the whole request.
 * @param url {string} the absolute request URL
 * @param headers {map of string to string} request headers
 * @param seconds {int} the limit
 * @return {http.BytesResponse} the response with a raw bytes body
 * @throws {Error} kind "timeout" past the limit (`expired`); otherwise as `http.getBytes`
 */
export func getBytes(
    url as string,
    headers as map of string to string,
    seconds as int) as http.BytesResponse {
    def t as task of http.BytesResponse init spawn {
        return http.getBytes($url, $headers);
    };
    try {
        return task.waitTimeout($t, $seconds * 1000);
    } catch (err) {
        if (not ($err.kind == "timeout") or task.poll($t)) {
            throw $err;
        }
    }
    task.cancel($t);
    task.discard($t);
    throw expired("GET", $url, $seconds);
}
