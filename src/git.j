# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * A thin wrapper over the `git` binary: the few plumbing calls jvc needs to
 * treat a git repository as a deck source. Everything runs against a **bare**
 * mirror in a local cache, so listing a deck's versions and reading its manifest
 * at each tag costs one clone rather than one checkout per version.
 *
 * The module is split so it stays testable without a network: the command
 * *builders* (`cloneArgv` / `fetchArgv` / ...) are pure functions returning an
 * argv, and only `run`, `availableAt` and `readBlobs` start a process. Every
 * call is explicit about its repository directory, so no process-wide working
 * directory is involved.
 *
 * **A mirror command trusts nothing in the environment about where the
 * repository is.** `os.run` hands git the whole environment, and git honours
 * `GIT_DIR` (and `GIT_OBJECT_DIRECTORY`, `GIT_COMMON_DIR`, ...) over `-C`. Run
 * from a git hook, which exports exactly those, `fetch --prune` would rewrite
 * the user's own branches. So every builder that addresses a bare mirror names
 * it with `--git-dir` (no upward discovery either) and starts from `env -u`,
 * which removes the variables that relocate a repository. `env` is the same
 * binary the `bin/jvc` shebang already needs. Working-tree builders
 * (`remoteUrlArgv`, `tagsAtArgv`, `lsTagsArgv`, ...) address the repository
 * with `-C` instead, which searches upward from the directory, because there
 * the user's own repository is the point. `lsTagsArgv` alone of them still
 * starts from `env -u`; the others keep the caller's environment.
 *
 * **The same prefix pins the locale and the transports.** `LC_ALL=C` (with
 * `LANGUAGE` removed) keeps git's messages in English, because a few of them
 * are matched (`isAmbiguousRef`) and a translated one would silently stop
 * matching. And `protocol.allow=never` with an explicit allowance for `https`,
 * `http`, `ssh`, `git` and `file` stops a `<scheme>://` URL from reaching a
 * `git-remote-<scheme>` helper that happens to be on PATH.
 *
 * **Nothing waits for a person or for ever.** The prefix sets
 * `GIT_TERMINAL_PROMPT=0`, aborts an HTTP transfer slower than 1000 bytes/s for
 * 30 s (`http.lowSpeedLimit` / `http.lowSpeedTime`), and, unless the
 * environment names its own (`GIT_SSH_COMMAND`, `GIT_SSH`), runs ssh with
 * `BatchMode=yes`, a 30 s connect timeout and keep-alives. Every command runs
 * in a process group of its own under a wall-clock limit (`NETWORK_SECONDS`
 * for `clone`, `fetch` and `ls-remote`, `LOCAL_SECONDS` for the rest); past
 * it the group is stopped and the call throws kind "timeout".
 *
 * Needs the `exec` capability, so this is a **default `jennifer` binary only**
 * path; a `tar.gz` deck from the registry never reaches it.
 * @module git
 * @example
 * import "./git.j" as git;
 * def r as git.Result init git.run(git.tagCommitsArgv("/cache/deck-routeros"));
 * # if ($r.ok) { for (def tc in git.parseTagCommits($r.output)) { ... } }
 */

use os;
use io;
use fs;
use strings;
use lists;
use hash;
use encoding;
use convert;
use binary;
import "semver.j" as semver;
import "./deadline.j" as deadline;

# The git executable. Resolved from PATH.
def const GIT as string init "git";

/** The wall-clock limit for a git command that talks to a remote, in seconds. */
export def const NETWORK_SECONDS as int init 300;

/** The wall-clock limit for a git command on a local repository, in seconds. */
export def const LOCAL_SECONDS as int init 60;

# The git commands that reach a remote, and so get NETWORK_SECONDS.
def const NETWORK_COMMANDS as list of string init ["clone", "fetch", "ls-remote"];

# The ssh git runs when the environment names none: never prompts, gives up on
# a host that does not answer within 30 s or goes silent for 30 s.
def const BATCH_SSH as string init "ssh -o BatchMode=yes -o ConnectTimeout=30 " +
    "-o ServerAliveInterval=15 -o ServerAliveCountMax=2";

# What `sh` runs to give a command a file as its standard input: `$0` is the
# file, the rest the command. `os.spawnWith` has no stdin of its own.
def const STDIN_SCRIPT as string init 'exec "$@" < "$0"';

# The environment variables that relocate a repository or its object store,
# from `git rev-parse --local-env-vars` minus the config ones (a proxy or an
# extra header set that way is legitimate for a fetch), plus the hook-time
# quarantine. Each one beats `-C` and some beat `--git-dir`, and an empty
# value is not the same as unset (`GIT_OBJECT_DIRECTORY=` breaks git), so they
# are removed with `env -u` rather than overwritten from inside jennifer.
def const RELOCATING as list of string init [
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_IMPLICIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_COMMON_DIR",
    "GIT_NAMESPACE",
    "GIT_GRAFT_FILE",
    "GIT_SHALLOW_FILE",
    "GIT_REPLACE_REF_BASE",
    "GIT_PREFIX",
    "GIT_QUARANTINE_PATH"
];

# The transports a remote URL may select. Everything else, `ext` and `fd`
# included, is refused by `protocol.allow=never`, which also covers a
# `<scheme>://` URL naming a `git-remote-<scheme>` helper found on PATH. `file`
# stays allowed because a local path is a legitimate source (and every test's).
def const ALLOWED_PROTOCOLS as list of string init ["https", "http", "ssh", "git", "file"];

# isolatedGit is the argv prefix for a git that sees none of RELOCATING, speaks
# the C locale, reaches only ALLOWED_PROTOCOLS, and never prompts or stalls on
# a slow transfer (see the module docs). `--no-replace-objects`
# keeps a `refs/replace/` entry from swapping the object a pinned commit id
# names. The locale is forced because callers match git's English messages;
# `LANGUAGE` is removed as well, since gettext consults it ahead of `LC_ALL`
# whenever the locale is not C.
func isolatedGit() {
    def argv as list of string init ["env"];
    for (def name in RELOCATING) {
        $argv[] = "-u";
        $argv[] = $name;
    }
    $argv[] = "-u";
    $argv[] = "LANGUAGE";
    $argv[] = "LC_ALL=C";
    $argv[] = "GIT_TERMINAL_PROMPT=0";
    if (os.getEnv("GIT_SSH_COMMAND") == "" and os.getEnv("GIT_SSH") == "") {
        $argv[] = "GIT_SSH_COMMAND=" + BATCH_SSH;
    }
    $argv[] = GIT;
    $argv[] = "--no-replace-objects";
    $argv[] = "-c";
    $argv[] = "http.lowSpeedLimit=1000";
    $argv[] = "-c";
    $argv[] = "http.lowSpeedTime=30";
    $argv[] = "-c";
    $argv[] = "protocol.allow=never";
    for (def proto in ALLOWED_PROTOCOLS) {
        $argv[] = "-c";
        $argv[] = "protocol." + $proto + ".allow=always";
    }
    return $argv;
}

# mirrorGit is the argv prefix addressing one bare mirror and nothing else:
# `--git-dir` both overrides the environment and stops git walking up to a
# parent repository when the mirror is damaged.
func mirrorGit(dir as string) {
    def argv as list of string init isolatedGit();
    $argv[] = "--git-dir=" + $dir;
    return $argv;
}

# withArgs appends args to an argv prefix.
func withArgs(prefix as list of string, args as list of string) {
    return lists.concat($prefix, $args);
}

/**
 * The outcome of one git invocation.
 * @field ok {bool} true when git exited 0
 * @field output {string} standard output (trailing newline trimmed)
 * @field error {string} standard error, for the failure message ("" when ok)
 * @field warning {string} standard error kept even on success, for git's ambiguity warning
 */
export def struct Result {
    ok as bool,
    output as string,
    error as string,
    warning as string
};

/**
 * Report whether a usable `git` is on PATH. Callers check this once and fail
 * with an actionable message rather than letting every git call fail obscurely.
 * @return {bool} true when `git --version` succeeds
 */
export func isAvailable() as bool {
    return availableAt(GIT);
}

# availableAt is isAvailable for a named executable, so the missing-binary
# path can be tested without removing git from PATH. `os.run` throws on an
# executable it cannot start, which is the answer "no", not an error.
func availableAt(exe as string) {
    try {
        def r as os.Result init os.run([$exe, "--version"]);
        return $r.exitCode == 0;
    } catch (err) {
        return false;
    }
}

/**
 * Run a git argv and capture its outcome. A non-zero exit is a `Result` with
 * `ok = false`, not a throw, so callers can turn it into their own error. The
 * run is bounded by `limitOf`.
 * @param argv {list of string} the full argv (a builder's output, or one
 *     starting with `git`)
 * @return {Result} the outcome
 * @throws {Error} kind "timeout" when git did not finish within the limit
 */
export func run(argv as list of string) as Result {
    return runFor($argv, limitOf($argv));
}

/**
 * The git command an argv runs: the first word after the git executable that
 * is not an option (or an option's value, for `-c` and `-C`).
 * @param argv {list of string} the full argv
 * @return {string} the command, e.g. "fetch", or "" when there is none
 */
export func commandOf(argv as list of string) as string {
    def at as int init lists.indexOf($argv, GIT);
    if ($at < 0) {
        return "";
    }
    def i as int init $at + 1;
    while ($i < len($argv)) {
        def word as string init $argv[$i];
        if ($word == "-c" or $word == "-C") {
            $i = $i + 2;
            continue;
        }
        if (strings.startsWith($word, "-")) {
            $i = $i + 1;
            continue;
        }
        return $word;
    }
    return "";
}

/**
 * The wall-clock limit for an argv: `NETWORK_SECONDS` for a command that
 * reaches a remote (`clone`, `fetch`, `ls-remote`), else `LOCAL_SECONDS`.
 * @param argv {list of string} the full argv
 * @return {int} the limit in seconds
 */
export func limitOf(argv as list of string) as int {
    if (lists.contains(NETWORK_COMMANDS, commandOf($argv))) {
        return NETWORK_SECONDS;
    }
    return LOCAL_SECONDS;
}

# stoppedError is the error for a git run the limit ended.
func stoppedError(argv as list of string, seconds as int) {
    def what as string init commandOf($argv);
    if ($what == "") {
        $what = $argv[0];
    }
    return Error{
        kind: "timeout",
        message: "git " + $what + " did not finish within " + convert.toString($seconds) +
            " s and was stopped",
        file: "",
        line: 0,
        col: 0
    };
}

/**
 * `run` with an explicit limit, in seconds (none at 0).
 * @param argv {list of string} the full argv
 * @param seconds {int} the limit
 * @return {Result} the outcome
 * @throws {Error} kind "timeout" when git did not finish within the limit
 */
export func runFor(argv as list of string, seconds as int) as Result {
    def done as deadline.Run;
    try {
        $done = deadline.runBytesWithin($argv, $seconds);
    } catch (err) {
        # A missing executable throws rather than exiting non-zero; the
        # contract here is a Result either way.
        return Result{
            ok: false,
            output: "",
            error: "cannot run " + $argv[0] + ": " + $err.message,
            warning: ""
        };
    }
    if ($done.stopped) {
        throw stoppedError($argv, $seconds);
    }
    def r as os.BytesResult init $done.result;
    # Captured as bytes: git did run, so output that is not UTF-8 is an answer
    # to report, not a failure to start it.
    def stderr as string init textOrEmpty($r.stderr);
    if (not ($r.exitCode == 0)) {
        def reason as string init strings.trim($stderr);
        if ($reason == "") {
            # Never an empty reason: a caller prints this after a colon.
            $reason = io.sprintf("git exited with status %d and no message", $r.exitCode);
        }
        return Result{ok: false, output: "", error: $reason, warning: ""};
    }
    if ($r.truncated) {
        return Result{ok: false, output: "", error: "git printed more than 16 MiB", warning: ""};
    }
    def stdout as string init "";
    try {
        $stdout = encoding.decode("utf-8", $r.stdout);
    } catch (err) {
        return Result{
            ok: false,
            output: "",
            error: "git printed output that is not UTF-8 text",
            warning: ""
        };
    }
    # Standard error is kept on success too. git reports an ambiguous refname
    # as a *warning* and still exits 0, so a caller that reads only the exit
    # code cannot tell "this name means one thing" from "this name means two
    # things and I picked one".
    return Result{
        ok: true,
        output: strings.trim($stdout),
        error: "",
        warning: strings.trim($stderr)
    };
}

/**
 * Report whether git warned that a name was ambiguous.
 *
 * Client specification 4.1.1 requires this warning to be treated as an error
 * rather than as noise: it is git saying a ref and an object share a name, and
 * on a hoster that allows such refs that is the shape of a substitution
 * attack, not a cosmetic complaint.
 *
 * The match is on git's English text, which every builder here guarantees by
 * running git under `LC_ALL=C`; standard error from a git started some other
 * way may be translated, and then this answers false.
 * @param text {string} the standard error captured from a git command
 * @return {bool} true when the text carries an ambiguity warning
 */
export func isAmbiguousRef(text as string) as bool {
    return strings.contains($text, "is ambiguous");
}

/**
 * Report whether a name could be read as a git object id.
 *
 * Git accepts an abbreviation of four or more hex characters, and accepts it
 * in either case, so anything in that shape occupies the same syntactic space
 * as an object and can be made to stand in front of one. A version tag never
 * looks like this: `0.1.0` and `v0.1.0` both carry a dot.
 * @param name {string} the ref name to judge
 * @return {bool} true when the name is hex of an object-id length
 */
export func looksLikeObjectId(name as string) as bool {
    # 64 is a SHA-256 repository's full id; a SHA-1 one tops out at 40.
    if (len($name) < 4 or len($name) > 64) {
        return false;
    }
    for (def ch in strings.chars(strings.lower($name))) {
        if (not strings.contains("0123456789abcdef", $ch)) {
            return false;
        }
    }
    return true;
}

# --- command builders (pure) ------------------------------------------------

/**
 * Report why a remote URL must not be handed to `git clone`, or "" when it may.
 *
 * Two shapes are refused before git sees them. A leading `-` is read by git
 * as an option (`--upload-pack=...` runs a command), and the `--` that
 * `cloneArgv` adds covers that only for the clone itself. A
 * `<transport>::<address>` URL selects a remote helper, and `ext::` runs an
 * arbitrary command; git disables `ext` by default, but a manifest is not the
 * place to find out whether this machine re-enabled it.
 *
 * A URL with leading or trailing whitespace, or any control character (below
 * U+0020, and U+007F), is refused too, rather than trimmed: callers use the
 * string as given.
 *
 * Any other unknown transport is left to git, which refuses it: the builders
 * run with `protocol.allow=never` and allow only `https`, `http`, `ssh`, `git`
 * and `file`, so a `<scheme>://` URL cannot reach a `git-remote-<scheme>`
 * helper on PATH.
 * @param url {string} the remote git URL from a manifest or a version record
 * @return {string} the reason the URL is refused, or "" when it is acceptable
 */
export func remoteProblem(url as string) as string {
    def u as string init $url;
    if (strings.trim($u) == "") {
        return "an empty git URL names no repository";
    }
    if (strings.startsWith(strings.trim($u), "-")) {
        return "refusing git URL \"" + strings.trim($u) + "\": it starts with `-`, " +
            "which git would read as an option";
    }
    # Checked as given, not trimmed: the callers clone, cache and lock the raw
    # string, so a leading space or a newline accepted here would key a second
    # mirror and land verbatim in `--git-dir=` and the lockfile.
    if (not (strings.trim($u) == $u)) {
        return "refusing git URL \"" + strings.trim($u) + "\": it has leading or " +
            "trailing whitespace";
    }
    for (def ch in strings.chars($u)) {
        def code as int init convert.toCodepoint($ch);
        if ($code < 0x20 or $code == 0x7f) {
            return "refusing git URL \"" + $u + "\": it holds a control character";
        }
    }
    def helper as int init strings.indexOf($u, "::");
    if ($helper > 0 and isTransportName($u[..$helper])) {
        return "refusing git URL \"" + $u + "\": the `<transport>::` form runs " +
            "a git remote helper, which can execute commands";
    }
    return "";
}

/**
 * Report whether a git URL reaches another machine: an `https://`, `http://`,
 * `ssh://` or `git://` URL, or the scp-like `[user@]host:path` that git reads as
 * ssh. A local path, a `file://` URL, or anything else is not.
 *
 * This is the check for a URL a **registry** supplies. A version record naming
 * `/home/me/private-repo` would otherwise have jvc clone and vendor the user's
 * own repository on the registry's say-so, and `jvc app install` would pick the
 * commit from that clone's own tags. A local repository stays usable, but only
 * as the user's own choice: a `[sources]` entry or a URL on the command line.
 * @param url {string} the git URL as received
 * @return {bool} true when it names a remote transport
 */
export func isNetworkRemote(url as string) as bool {
    def u as string init strings.lower($url);
    for (def scheme in ["https://", "http://", "ssh://", "git://"]) {
        if (strings.startsWith($u, $scheme)) {
            return len($u) > len($scheme);
        }
    }
    if (strings.contains($u, "://")) {
        return false;
    }
    # git's own rule for the scp form: a colon with no slash before it. A path
    # starting `/` or `.` has its slash first, so it is never one.
    def colon as int init strings.indexOf($u, ":");
    if ($colon < 1) {
        return false;
    }
    return not strings.contains($u[..$colon], "/");
}

# isTransportName reports whether text could be the `<transport>` of git's
# remote-helper syntax: letters, digits, `+`, `-` and `.`, as in a URL scheme.
# A real URL has `:` or `/` before any `::` in its path, so it never matches.
func isTransportName(text as string) {
    for (def ch in strings.chars(strings.lower($text))) {
        if (not strings.contains("abcdefghijklmnopqrstuvwxyz0123456789+-.", $ch)) {
            return false;
        }
    }
    return true;
}

/**
 * Build the argv that mirrors a remote into a bare cache directory. A bare
 * mirror is what makes every later read (`show`, `archive`) a local operation.
 * The `--` keeps a URL from being read as an option; `remoteProblem` is the
 * check to run first.
 * @param url {string} the remote git URL
 * @param dir {string} the cache directory to create (absent or empty)
 * @return {list of string} the git argv
 */
export func cloneArgv(url as string, dir as string) as list of string {
    return withArgs(isolatedGit(), ["clone", "--bare", "--quiet", "--", $url, $dir]);
}

/**
 * Build the argv that refreshes an existing mirror, pruning deleted tags so a
 * retracted version stops resolving.
 *
 * Tags are fetched with a **forced** refspec. Without it a tag moved upstream
 * is refused ("would clobber existing tag") on every refresh from then on,
 * which wedges the mirror for good. Following the move is safe: the lockfile
 * pins the commit, and `gitsource` compares commits, never tag names. There
 * is no `--quiet`, so a refused ref reaches the error rather than vanishing.
 * @param dir {string} the cache directory
 * @return {list of string} the git argv
 */
export func fetchArgv(dir as string) as list of string {
    return withArgs(
        mirrorGit($dir),
        [
            "fetch",
            "--prune",
            "--prune-tags",
            "origin",
            "+refs/heads/*:refs/heads/*",
            "+refs/tags/*:refs/tags/*"
        ]);
}

/**
 * Build the argv that prints every value of one config key of a mirror, one
 * per line (git exits 1 when the key is unset).
 * @param dir {string} the bare mirror (the git directory itself)
 * @param key {string} the config key, e.g. "jvc.url"
 * @return {list of string} the git argv
 */
export func configGetArgv(dir as string, key as string) as list of string {
    return withArgs(mirrorGit($dir), ["config", "--get-all", $key]);
}

/**
 * Build the argv that sets one config key of a mirror, replacing any value.
 * @param dir {string} the bare mirror (the git directory itself)
 * @param key {string} the config key, e.g. "jvc.url"
 * @param value {string} the value
 * @return {list of string} the git argv
 */
export func configSetArgv(dir as string, key as string, value as string) as list of string {
    return withArgs(mirrorGit($dir), ["config", "--replace-all", $key, $value]);
}

/**
 * Build the argv that lists every tag in a mirror with the commit it names, in
 * one process: see `parseTagCommits`.
 * @param dir {string} the cache directory
 * @return {list of string} the git argv
 */
export func tagCommitsArgv(dir as string) as list of string {
    return withArgs(
        mirrorGit($dir),
        [
            "for-each-ref",
            "--format=%(refname:strip=2)%09%(objecttype)%09%(objectname)" +
                "%09%(*objecttype)%09%(*objectname)",
            "refs/tags"
        ]);
}

/**
 * One tag and the commit it names.
 * @field tag {string} the tag name, without `refs/tags/`
 * @field commit {string} the commit id, or "" when the tag does not peel to a
 *     commit at all (a tag of a tree or a blob)
 */
export def struct TagCommit {
    tag as string,
    commit as string
};

/**
 * Parse `tagCommitsArgv` output. A lightweight tag names its commit; an
 * annotated tag names itself, and `%(*objecttype)` / `%(*objectname)` give the
 * object it peels to. git peels those **fully**, through any chain of tags to
 * the first object that is not a tag, so a tag of a tag still yields its
 * commit. A tag that peels to something other than a commit (a tree, a blob)
 * gets an empty commit, for the caller to skip or reject. An older git that
 * peels only once leaves a tag-of-a-tag empty too; `gitsource.commitOfTag`
 * falls back to `rev-parse`.
 * @param output {string} the command's standard output
 * @return {list of TagCommit} one entry per tag, in git's order
 */
export func parseTagCommits(output as string) as list of TagCommit {
    def out as list of TagCommit init [];
    for (def line in strings.split($output, "\n")) {
        if (strings.trim($line) == "") {
            continue;
        }
        # A lightweight tag leaves the peeled columns empty, and `run` trims
        # the output, so the last line may have lost them: pad back to five.
        def f as list of string init strings.split($line, "\t");
        while (len($f) < 5) {
            $f[] = "";
        }
        def commit as string init "";
        if ($f[1] == "commit") {
            $commit = $f[2];
        } elseif ($f[1] == "tag" and $f[3] == "commit") {
            $commit = $f[4];
        }
        $out[] = TagCommit{tag: $f[0], commit: $commit};
    }
    return $out;
}

/**
 * Build the argv that lists every tag in a working tree's repository.
 *
 * This is a **working-tree** builder. It addresses the repository with `-C`,
 * and git then searches upward from that directory for a repository, which is
 * right for a project checkout (run from a subdirectory, it still finds the
 * project) and wrong for a mirror: a damaged or missing mirror would answer
 * with whatever repository encloses it. Like the mirror builders it starts
 * from `env -u`, so an exported `GIT_DIR` cannot redirect it either. For a
 * bare mirror use `tagCommitsArgv`, which names it with `--git-dir`.
 * @param dir {string} the working tree
 * @return {list of string} the git argv
 */
export func lsTagsArgv(dir as string) as list of string {
    return withArgs(isolatedGit(), ["-C", $dir, "tag", "--list"]);
}

/**
 * Fully qualify a tag name, so a tag is read as a tag and nothing else.
 *
 * git resolves a bare name by walking a precedence list (`refs/<name>`,
 * then `refs/tags/<name>`, then `refs/heads/<name>`, ...), and it resolves a
 * name that looks like an abbreviated object id as that object. Both make a
 * bare name a guess. Where the caller means "the tag", saying `refs/tags/`
 * removes the guess: a branch, a stray ref, or an object of the same name
 * cannot answer instead.
 *
 * A name that is already fully qualified is left alone, so this is safe to
 * apply twice.
 * @param tag {string} the tag name
 * @return {string} the unambiguous ref path for that tag
 */
export func tagRef(tag as string) as string {
    if (strings.startsWith($tag, "refs/")) {
        return $tag;
    }
    return "refs/tags/" + $tag;
}

/**
 * Build the argv that prints one file's contents at a ref, without a checkout.
 * To read the same file at many commits, `readBlobs` does it in one process.
 * @param dir {string} the bare mirror (the git directory itself)
 * @param ref {string} the tag, branch, or commit
 * @param path {string} the repository-relative file path
 * @return {list of string} the git argv
 */
export func showArgv(dir as string, ref as string, path as string) as list of string {
    return withArgs(mirrorGit($dir), ["show", $ref + ":" + $path]);
}

/**
 * Build the argv that reads many objects in one process: `git cat-file
 * --batch`, which takes one object name per line on standard input and answers
 * each in turn. See `readBlobs`, which feeds it and parses the answer.
 * @param dir {string} the bare mirror (the git directory itself)
 * @return {list of string} the git argv
 */
export func catFileArgv(dir as string) as list of string {
    return withArgs(mirrorGit($dir), ["cat-file", "--batch"]);
}

/**
 * One object read by `readBlobs`.
 * @field spec {string} the object name that was asked for (`<commit>:<path>`)
 * @field kind {string} the object type git reported ("blob" for a file,
 *     "tree" for a directory, ...), or "missing" when no such object exists
 *     (at a commit, a path that is absent), or "ambiguous"
 * @field content {string} the object's contents as utf-8 text, for a blob
 *     ("" otherwise)
 */
export def struct Blob {
    spec as string,
    kind as string,
    content as string
};

/**
 * The outcome of `readBlobs`: one `Blob` per object name asked for, in order,
 * or why the batch could not be read.
 * @field ok {bool} true when every object name was answered
 * @field blobs {list of Blob} one per object name, in the order asked (empty on failure)
 * @field error {string} the failure reason ("" when ok)
 */
export def struct Blobs {
    ok as bool,
    blobs as list of Blob,
    error as string
};

# blobsFailed builds a failed Blobs with a message.
func blobsFailed(message as string) {
    def none as list of Blob init [];
    return Blobs{ok: false, blobs: $none, error: $message};
}

/**
 * Read many objects out of a mirror in one `git cat-file --batch` process,
 * rather than one `git show` each. The usual object name is
 * `<commit>:<path>`, one file at one commit.
 *
 * Address a commit by its id rather than by a tag: the id is what the caller
 * already resolved, and a tag can move under a concurrent mirror refresh
 * between listing and reading.
 *
 * An absent object is not a failure: it comes back with kind "missing", and a
 * directory where a file was expected comes back with its own kind ("tree").
 * The answers are git's protocol words, not translated messages.
 * @param dir {string} the bare mirror (the git directory itself)
 * @param specs {list of string} the object names to read
 * @return {Blobs} the objects, or the reason they could not be read
 */
export func readBlobs(dir as string, specs as list of string) as Blobs {
    def none as list of Blob init [];
    if (len($specs) == 0) {
        return Blobs{ok: true, blobs: $none, error: ""};
    }
    def lines as list of string init [];
    for (def spec in $specs) {
        # One name per line is the whole protocol, so a name holding a line
        # break would be read as two requests and shift every later answer.
        if (strings.contains($spec, "\n") or strings.contains($spec, "\r")) {
            return blobsFailed("cannot read \"" + $spec + "\": the object name holds a line break");
        }
        $lines[] = $spec;
    }
    return readBlobsFor($dir, $lines, LOCAL_SECONDS);
}

# readBlobsFor is readBlobs's run, with its limit in seconds. The object names
# reach `cat-file` through a temporary file, since a bounded child has no
# stdin to write to. Throws kind "timeout" past the limit.
func readBlobsFor(dir as string, specs as list of string, seconds as int) {
    def input as string init "";
    try {
        $input = fs.makeTempFile("", "jvc-blobs");
        fs.writeString($input, strings.join($specs, "\n") + "\n");
    } catch (err) {
        removeQuietly($input);
        return blobsFailed("cannot stage the object names: " + $err.message);
    }
    defer removeQuietly($input);
    def argv as list of string init lists.concat(
        ["sh", "-c", STDIN_SCRIPT, $input],
        catFileArgv($dir));
    # Bytes, not text: a tree or a binary blob at a manifest path arrives as
    # raw object content, which parseBlobs classifies instead of rejecting.
    def done as deadline.Run;
    try {
        $done = deadline.runBytesWithin($argv, $seconds);
    } catch (err) {
        return blobsFailed("cannot run " + $argv[0] + ": " + $err.message);
    }
    if ($done.stopped) {
        throw stoppedError($argv, $seconds);
    }
    def r as os.BytesResult init $done.result;
    if (not ($r.exitCode == 0)) {
        def reason as string init strings.trim(textOrEmpty($r.stderr));
        if ($reason == "") {
            $reason = io.sprintf("git exited with status %d and no message", $r.exitCode);
        }
        return blobsFailed($reason);
    }
    if ($r.truncated) {
        return blobsFailed("git cat-file printed more than 16 MiB");
    }
    return parseBlobs($r.stdout, $specs);
}

# removeQuietly removes a file, ignoring failure: it is only ever cleanup.
func removeQuietly(target as string) {
    if ($target == "") {
        return;
    }
    try {
        fs.remove($target);
    } catch (err) {
        return;
    }
}

# textOrEmpty decodes captured bytes as UTF-8, or gives "" for bytes that are
# not: a message that cannot be shown is no worse than none, and the caller
# falls back to the exit status.
func textOrEmpty(b as bytes) {
    try {
        return encoding.decode("utf-8", $b);
    } catch (err) {
        return "";
    }
    return "";
}

/**
 * Parse `git cat-file --batch` output against the object names that produced
 * it. Each answer is a header line, `<oid> <type> <size>` followed by exactly
 * `<size>` **bytes** of content and a newline, or `<name> missing` (or
 * `<name> ambiguous`) alone. The size counts bytes, not characters, so the
 * walk is over the raw output: a manifest holding any non-ASCII text would
 * otherwise throw every later answer off.
 * @param output {bytes} the command's raw standard output
 * @param specs {list of string} the object names, in the order they were sent
 * @return {Blobs} one Blob per name, or the reason the output does not parse
 */
export func parseBlobs(output as bytes, specs as list of string) as Blobs {
    def out as list of Blob init [];
    def nl as bytes init encoding.encode("utf-8", "\n");
    def pos as int init 0;
    for (def spec in $specs) {
        def eol as int init binary.indexOf($output, $nl, $pos);
        if ($eol < 0) {
            return blobsFailed("git cat-file stopped before answering \"" + $spec + "\"");
        }
        def header as string init "";
        try {
            $header = encoding.decode("utf-8", $output[$pos..$eol]);
        } catch (err) {
            return blobsFailed("git cat-file answered \"" + $spec + "\" with an unreadable header");
        }
        $pos = $eol + 1;
        if ($header == $spec + " missing") {
            $out[] = Blob{spec: $spec, kind: "missing", content: ""};
            continue;
        }
        if ($header == $spec + " ambiguous") {
            $out[] = Blob{spec: $spec, kind: "ambiguous", content: ""};
            continue;
        }
        def f as list of string init strings.split($header, " ");
        def size as int init -1;
        if (len($f) == 3) {
            try {
                $size = convert.toInt($f[2]);
            } catch (err) {
                $size = -1;
            }
        }
        if ($size < 0) {
            return blobsFailed("git cat-file answered \"" + $spec + "\" with \"" + $header + "\"");
        }
        if ($pos + $size + 1 > len($output)) {
            return blobsFailed("git cat-file output for \"" + $spec + "\" is cut short");
        }
        def content as string init "";
        if ($f[1] == "blob") {
            try {
                $content = encoding.decode("utf-8", $output[$pos..$pos + $size]);
            } catch (err) {
                return blobsFailed("\"" + $spec + "\" is not utf-8 text");
            }
        }
        $pos = $pos + $size + 1;
        $out[] = Blob{spec: $spec, kind: $f[1], content: $content};
    }
    return Blobs{ok: true, blobs: $out, error: ""};
}

/**
 * Build the argv that resolves a ref to the commit SHA it points at. The
 * `^{commit}` peel matters for annotated tags, whose own object id is the tag,
 * not the commit.
 * @param dir {string} the bare mirror (the git directory itself)
 * @param ref {string} the tag, branch, or commit
 * @return {list of string} the git argv
 */
export func revParseArgv(dir as string, ref as string) as list of string {
    # Single-quoted: a double-quoted "^{commit}" would lex `{` as an
    # interpolation slot.
    return withArgs(mirrorGit($dir), ["rev-parse", $ref + '^{commit}']);
}

/**
 * Build the argv that writes a ref's tree to a tar file. jvc unpacks that tar
 * through the same `src/`-only vendor path a registry `.tar.gz` takes, so a git
 * deck and a published deck install identically.
 * @param dir {string} the bare mirror (the git directory itself)
 * @param ref {string} the tag, branch, or commit
 * @param outFile {string} the tar file to write
 * @return {list of string} the git argv
 */
export func archiveArgv(dir as string, ref as string, outFile as string) as list of string {
    return withArgs(mirrorGit($dir), ["archive", "--format=tar", "--output=" + $outFile, $ref]);
}

/**
 * `archiveArgv` restricted to some top-level paths of the tree. Every path
 * must exist at the ref (git refuses a pathspec that matches nothing; see
 * `topLevelArgv`), and the list must not be empty, or the whole tree is
 * archived.
 * @param dir {string} the bare mirror (the git directory itself)
 * @param ref {string} the tag, branch, or commit
 * @param outFile {string} the tar file to write
 * @param paths {list of string} the paths to archive
 * @return {list of string} the git argv
 */
export func archivePathsArgv(
    dir as string,
    ref as string,
    outFile as string,
    paths as list of string) as list of string {
    return withArgs(
        mirrorGit($dir),
        lists.concat(["archive", "--format=tar", "--output=" + $outFile, $ref, "--"], $paths));
}

/**
 * Build the argv that lists the names at the top level of a ref's tree, one
 * per line.
 * @param dir {string} the bare mirror (the git directory itself)
 * @param ref {string} the tag, branch, or commit
 * @return {list of string} the git argv
 */
export func topLevelArgv(dir as string, ref as string) as list of string {
    return withArgs(mirrorGit($dir), ["ls-tree", "--name-only", $ref]);
}

/** The largest tar file `git archive` may write for jvc to read: 64 MiB, the HTTP download cap. */
export def const MAX_ARCHIVE_BYTES as int init 67108864;

/**
 * Read a tar file `git archive` wrote, refusing one past `MAX_ARCHIVE_BYTES`
 * before reading it.
 * @param file {string} the tar file
 * @param what {string} what it holds, for the message (`@acme/beta 1.0.0`)
 * @return {bytes} its contents
 * @throws {Error} kind "limit" past the cap
 */
export func readArchive(file as string, what as string) as bytes {
    def size as int init fs.stat($file).size;
    if ($size > MAX_ARCHIVE_BYTES) {
        throw Error{
            kind: "limit",
            message: "the git archive of " + $what + " is " + convert.toString($size) +
                " bytes, more than the " + convert.toString(MAX_ARCHIVE_BYTES) + " allowed",
            file: "",
            line: 0,
            col: 0
        };
    }
    return fs.readBytes($file);
}

# --- tag handling (pure) ----------------------------------------------------

/**
 * Split `git tag --list` output into tag names, dropping blank lines.
 * @param output {string} the command's standard output
 * @return {list of string} the tag names
 */
export func parseTags(output as string) as list of string {
    def out as list of string init [];
    for (def line in strings.split($output, "\n")) {
        def tag as string init strings.trim($line);
        if (not ($tag == "")) {
            $out[] = $tag;
        }
    }
    return $out;
}

/**
 * Return the version a tag names, or "" when the tag is not a version tag. Both
 * `v1.2.0` and `1.2.0` are accepted (the `v` prefix is the common convention and
 * is not part of the SemVer string); anything else is ignored, so release tags
 * can live alongside `latest`, `nightly`, and the like. One lowercase `v` is
 * dropped and what remains must be valid SemVer (`semver.isValid`), so `V1.2.0`
 * and `vv1.2.0` are not version tags.
 * @param tag {string} the git tag
 * @return {string} the SemVer version, or "" when the tag is not one
 */
export func versionOfTag(tag as string) as string {
    def v as string init $tag;
    if (strings.startsWith($v, "v")) {
        $v = $v[1..len($v)];
    }
    if (not semver.isValid($v)) {
        return "";
    }
    return $v;
}

/**
 * Build the local cache directory name for a git URL: the repository's last path
 * segment (readable at a glance) plus the first 128 bits of the URL's SHA-256,
 * as 32 hex digits. The name is only a key: `gitsource.ensureMirror` still
 * checks that the mirror found under it was cloned from this exact URL.
 * @param url {string} the remote git URL
 * @return {string} the directory name
 */
export func cacheDirName(url as string) as string {
    def digest as string init encoding.toText(
        "hex",
        hash.compute("sha256", encoding.encode("utf-8", $url)));
    def short as string init $digest[..32];
    # The last non-empty "/"-separated segment.
    def base as string init "";
    for (def seg in strings.split($url, "/")) {
        if (not ($seg == "")) {
            $base = $seg;
        }
    }
    if (strings.endsWith($base, ".git")) {
        $base = $base[..len($base) - 4];
    }
    if ($base == "") {
        $base = "repo";
    }
    return $base + "-" + $short;
}

/**
 * Build the argv that prints a remote's fetch URL.
 * @param dir {string} the working tree
 * @param remote {string} the remote's name, usually "origin"
 * @return {list of string} the git argv
 */
export func remoteUrlArgv(dir as string, remote as string) as list of string {
    return [GIT, "-C", $dir, "remote", "get-url", $remote];
}

/**
 * Build the argv that lists the tags pointing at a commit-ish.
 * @param dir {string} the working tree
 * @param ref {string} the commit-ish, usually "HEAD"
 * @return {list of string} the git argv
 */
export func tagsAtArgv(dir as string, ref as string) as list of string {
    return [GIT, "-C", $dir, "tag", "--points-at", $ref];
}

/**
 * Build the argv that resolves a tag to the commit it points at, printing
 * nothing and failing when there is no such tag.
 * @param dir {string} the working tree
 * @param tag {string} the tag name
 * @return {list of string} the git argv
 */
export func tagCommitArgv(dir as string, tag as string) as list of string {
    return [GIT, "-C", $dir, "rev-parse", "--verify", "--quiet", tagRef($tag) + '^{commit}'];
}

/**
 * Build the argv that counts the commits on each side of a tag and HEAD,
 * printing "<only in the tag> <only in HEAD>".
 * @param dir {string} the working tree
 * @param tag {string} the tag name
 * @return {list of string} the git argv
 */
export func tagHeadCountsArgv(dir as string, tag as string) as list of string {
    return [
        GIT,
        "-C",
        $dir,
        "rev-list",
        "--left-right",
        "--count",
        tagRef($tag) + '^{commit}...HEAD'
    ];
}

/**
 * Normalise a remote URL to the `https://` clone URL a registry can fetch.
 *
 * A `git@host:owner/name.git` remote is the common case for a repository you
 * push to, and it is useless to a registry: it names a transport only the
 * pusher can use. The registry needs a URL it can read anonymously.
 *
 * **Credentials are removed.** A CI checkout commonly records its token in the
 * remote (`https://x-access-token:TOKEN@github.com/o/r.git`); the result is sent
 * to a registry and printed, so any user information in the authority is
 * dropped. An ssh port is dropped too, since it says nothing about https.
 * @param url {string} the remote URL as git reports it
 * @return {string} an http(s) (or anonymous `git://`) URL with no
 *     credentials, or "" for a local path or any form a registry cannot read
 */
export func httpsRemote(url as string) as string {
    def out as string init strings.trim($url);
    def scheme as int init strings.indexOf($out, "://");
    if ($scheme < 0) {
        return scpToHttps($out);
    }
    def proto as string init strings.lower($out[..$scheme]);
    def rest as string init $out[$scheme + 3..len($out)];
    def authority as string init $rest;
    def tail as string init "";
    def slash as int init strings.indexOf($rest, "/");
    if ($slash >= 0) {
        $authority = $rest[..$slash];
        $tail = $rest[$slash..len($rest)];
    }
    def host as string init afterLastAt($authority);
    if ($host == "") {
        return "";
    }
    if ($proto == "https" or $proto == "http" or $proto == "git") {
        return $proto + "://" + $host + $tail;
    }
    if ($proto == "ssh" or $proto == "git+ssh" or $proto == "ssh+git") {
        return "https://" + withoutPort($host) + $tail;
    }
    return "";
}

# scpToHttps turns git's scp-like `[user@]host:path` into https, or returns ""
# for anything else (a local path has a `/` before any `:`, or no `:` at all).
func scpToHttps(text as string) {
    def colon as int init strings.indexOf($text, ":");
    if ($colon <= 0) {
        return "";
    }
    def before as string init $text[..$colon];
    if (strings.contains($before, "/")) {
        return "";
    }
    def host as string init afterLastAt($before);
    def rest as string init $text[$colon + 1..len($text)];
    while (strings.startsWith($rest, "/")) {
        $rest = $rest[1..len($rest)];
    }
    if ($host == "" or $rest == "" or strings.contains($host, " ")) {
        return "";
    }
    return "https://" + $host + "/" + $rest;
}

# afterLastAt drops user information (`user:secret@`) from an authority. The
# last `@` is the separator, since a password may itself contain one.
func afterLastAt(authority as string) {
    def parts as list of string init strings.split($authority, "@");
    return $parts[len($parts) - 1];
}

# withoutPort drops a `:port` from a host, leaving a bracketed IPv6 literal
# whole.
func withoutPort(host as string) {
    if (strings.startsWith($host, "[")) {
        def close as int init strings.indexOf($host, "]");
        if ($close > 0) {
            return $host[..$close + 1];
        }
        return $host;
    }
    def colon as int init strings.indexOf($host, ":");
    if ($colon >= 0) {
        return $host[..$colon];
    }
    return $host;
}

/**
 * Build the argv that asks a remote whether it has a tag.
 *
 * A tag that exists only locally is invisible to anything that reads the
 * repository over the network, which is exactly what a registry does.
 * @param dir {string} the working tree
 * @param remote {string} the remote to ask, usually "origin"
 * @param tag {string} the tag to look for
 * @return {list of string} the git argv
 */
export func lsRemoteTagArgv(dir as string, remote as string, tag as string) as list of string {
    return [GIT, "-C", $dir, "ls-remote", "--tags", $remote, "refs/tags/" + $tag];
}

/**
 * Which spelling a repository already uses for release tags: `v1.2.3` or the
 * bare `1.2.3`.
 *
 * Both are common and jvc reads either, so advice that names one has to name
 * the one the repository has settled on. Suggesting the other would have the
 * user create a second convention beside their first, which nothing later can
 * tell apart from a mistake.
 * @param tags {list of string} the repository's existing tags
 * @return {string} `"v"` when the prefixed spelling leads, otherwise `""`
 */
export func tagPrefix(tags as list of string) as string {
    def prefixed as int init 0;
    def bare as int init 0;
    for (def tag in $tags) {
        if (not semver.isValid(versionOfTag($tag))) {
            continue;
        }
        if (strings.startsWith($tag, "v")) {
            $prefixed = $prefixed + 1;
        } else {
            $bare = $bare + 1;
        }
    }
    if ($prefixed > $bare) {
        return "v";
    }
    return "";
}

/**
 * Build the argv that lists the configured remotes.
 * @param dir {string} the working tree
 * @return {list of string} the git argv
 */
export func remotesArgv(dir as string) as list of string {
    return [GIT, "-C", $dir, "remote"];
}

/**
 * The host a clone URL names, for telling one forge from another. Built on
 * `httpsRemote`, so user information never comes back as part of the host.
 * @param url {string} the remote URL, in either the ssh or the https spelling
 * @return {string} the hostname, or "" when there is none to read
 */
export func hostOfRemote(url as string) as string {
    def out as string init httpsRemote(strings.trim($url));
    def scheme as int init strings.indexOf($out, "://");
    if ($scheme < 0) {
        return "";
    }
    $out = $out[$scheme + 3..len($out)];
    def slash as int init strings.indexOf($out, "/");
    if ($slash >= 0) {
        $out = $out[..$slash];
    }
    return strings.lower($out);
}
