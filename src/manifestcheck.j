# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0

/**
 * The one check of a loaded manifest's contents, shared by every verb that
 * acts on one: `install` and `update` on the project's own, `jvc new` on the
 * frame it composes from an engine's template, and `publish` on the deck about
 * to be released.
 *
 * **One validator, so the verbs cannot drift apart.** Publish once checked the
 * dependency tables but not `bin` or `bin-dir`, and `jvc new` checked nothing,
 * so a published engine's template could set a frame's `bin-dir` to a
 * directory on the user's PATH. `manifest.parse` checks shape (types, folded
 * duplicates); this module checks meaning (names, constraints, paths, URLs).
 *
 * It is a module of its own, not part of `manifest.j`, because the
 * `[registries]` key check needs `scopemap`, which imports `manifest`.
 * @module manifestcheck
 * @example
 * import "./manifestcheck.j" as manifestcheck;
 * for (def line in manifestcheck.problems($m)) {
 *     io.printf("%s\n", $line);
 * }
 */

use strings;
use lists;
use maps;
use convert;
import "./manifest.j" as manifest;
import "./deckname.j" as deckname;
import "./constraint.j" as constraint;
import "./enginerange.j" as enginerange;
import "./scopemap.j" as scopemap;
import "./safepath.j" as safepath;

/**
 * List what is wrong with a manifest, one line each, or an empty list when
 * nothing is. Checked: deck names and constraints in `[decks]`, `[dev-decks]`
 * and `[conflicts]`, ranges in `[engines]`, names in `[sources]`, `bin`
 * and `bin-dir`, and `[registries]` keys and values. An empty constraint is
 * refused (write `*`), as the registry refuses it at publish. The range of a
 * `jennifer` or `jennifer-tiny` engine takes only the two forms `enginerange`
 * accepts, `>=X.Y.Z` and `>=X.Y.Z <A.B.C` with the bound above the floor, which
 * is also all the interpreter's `# pragma-jennifer-version` takes.
 *
 * A constraint outside the grammar matches nothing, so unchecked it surfaces as
 * a misleading "no version satisfies" in `[decks]`, and in `[conflicts]` as no
 * conflict at all, which is the dangerous direction. A `[registries]` key that
 * is not a scope pattern is never consulted, so the scope it was meant to pin
 * silently resolves at the catch-all; two keys that fold to one scope are two
 * answers to a question that must have one. A value that is not an http(s) URL
 * fails every install with a connection error that names no table.
 * @param m {manifest.Manifest} the loaded manifest
 * @return {list of string} the problems, empty when the manifest is usable
 */
export func problems(m as manifest.Manifest) as list of string {
    def out as list of string init [];
    $out = lists.concat($out, constraintProblems("decks", $m.decks));
    $out = lists.concat($out, constraintProblems("dev-decks", $m.devDecks));
    $out = lists.concat($out, constraintProblems("conflicts", $m.conflicts));
    for (def dep in $m.engines) {
        if (isBlank($dep.constraint)) {
            $out[] = emptyProblem("engines", $dep.name);
        } elseif (enginerange.isEngineKey($dep.name)) {
            def parsed as enginerange.Range init enginerange.parse($dep.constraint);
            if (not $parsed.ok) {
                $out[] = "[engines] " + $dep.name + " = \"" + $dep.constraint +
                    "\": not a valid engine range (" + $parsed.problem + "); write " +
                    enginerange.FORMS;
            }
        } elseif (not constraint.isValidConstraint($dep.constraint)) {
            $out[] = "[engines] " + $dep.name + " = \"" + $dep.constraint +
                "\": not a valid constraint";
        }
    }
    for (def dep in $m.sources) {
        if (not isDeckName($dep.name)) {
            $out[] = "[sources] " + $dep.name + ": not a valid deck name";
        }
    }
    # bin-dir is joined onto the project and commands are linked into it, so a
    # cloned project, or an engine's frame template, must not be able to point
    # it at `~/.local/bin`.
    if (not ($m.pkg.binDir == "") and not safepath.isSafeRelative($m.pkg.binDir)) {
        $out[] = "[package] bin-dir = \"" + $m.pkg.binDir +
            "\": must be a relative path inside the project";
    }
    if (not ($m.pkg.bin == "") and not safepath.isSafeRelative($m.pkg.bin)) {
        $out[] = "[package] bin = \"" + $m.pkg.bin +
            "\": must be a relative path inside the deck";
    }
    for (def line in registryProblems($m.registries)) {
        $out[] = $line;
    }
    return $out;
}

/**
 * List what is wrong with a `[registries]` table, one line each: a key that is
 * not a scope wildcard or the catch-all, two keys naming one scope, and a value
 * that is not a registry URL. Run on its own by the verbs that read nothing
 * else of the project (`claim`, `query`, an app install), since a key the
 * lookup never consults sends that scope's name, and any credential, to the
 * catch-all or the default without a word.
 * @param registries {list of manifest.Dependency} the `[registries]` entries
 * @return {list of string} the problems, empty when the table is usable
 */
export func registryProblems(registries as list of manifest.Dependency) as list of string {
    def out as list of string init [];
    def seen as map of string to string init {};
    for (def dep in $registries) {
        def key as string init deckname.fold($dep.name);
        if (not scopemap.isPattern($dep.name)) {
            $out[] = "[registries] " + $dep.name + ": not a scope mapping key" +
                keySuggestion($dep.name);
        } elseif (maps.has($seen, $key)) {
            $out[] = "[registries] " + $dep.name + " and " + $seen[$key] +
                " name the same scope";
        } else {
            $seen[$key] = $dep.name;
            def why as string init registryUrlProblem($dep.constraint);
            if (not ($why == "")) {
                $out[] = "[registries] " + $dep.name + " = \"" + $dep.constraint +
                    "\": not a registry URL (an http:// or https:// base URL): " + $why;
            }
        }
    }
    return $out;
}

# keySuggestion names the scope wildcard a bad key most likely meant: a bare
# scope (`@acme`, or `acme`) or one deck of it (`@acme/tool`) all mean
# `@acme/*`, the last because a deck is never a key. "" when no scope can be
# read from it.
func keySuggestion(key as string) {
    def scope as string init deckname.fold($key);
    if (strings.startsWith($scope, "@")) {
        $scope = $scope[1..len($scope)];
    }
    def slash as int init strings.indexOf($scope, "/");
    if ($slash >= 0) {
        $scope = $scope[..$slash];
    }
    if (not deckname.isScopeIdent($scope)) {
        return "";
    }
    return " (a key maps a whole scope: write \"@" + $scope + "/" + scopemap.CATCH_ALL + "\")";
}

/**
 * Report whether a `[registries]` value is an absolute http(s) URL with a
 * host. Anything else is stored without complaint and then fails every install
 * with a connection error that names no table. See `registryUrlProblem`.
 * @param url {string} the mapping value
 * @return {bool} true when it can be a registry's base URL
 */
export func isRegistryUrl(url as string) as bool {
    return registryUrlProblem($url) == "";
}

/**
 * Say why a text is not a registry base URL, or "" when it is one: `http://`
 * or `https://` (either case), then a host, an optional port and an optional
 * path. Refused, rather than cleaned up:
 *
 * | Part | Why |
 * | --- | --- |
 * | userinfo (`user@`) | a credential in the URL, and the text before `@` reads as a host to a person but not to the client |
 * | query (`?`), fragment (`#`) | neither belongs in a base URL; `http://evil.example?@127.0.0.1` names `evil.example` to the client |
 * | whitespace, a control character (C0, DEL, C1) | never part of a URL; one can hide the rest of the text in a terminal |
 * @param url {string} the text as given (not trimmed)
 * @return {string} the reason, or ""
 */
export func registryUrlProblem(url as string) as string {
    for (def ch in strings.chars($url)) {
        def code as int init convert.toCodepoint($ch);
        if ($code <= 0x20 or ($code >= 0x7f and $code <= 0x9f)) {
            return "it holds whitespace or a control character";
        }
    }
    def u as string init strings.lower($url);
    def rest as string init "";
    if (strings.startsWith($u, "https://")) {
        $rest = $url[len("https://")..len($url)];
    } elseif (strings.startsWith($u, "http://")) {
        $rest = $url[len("http://")..len($url)];
    } else {
        return "it is not an http:// or https:// URL";
    }
    if (strings.contains($rest, "?") or strings.contains($rest, "#")) {
        return "a registry base URL takes no query (?) or fragment (#)";
    }
    def authority as string init $rest;
    def slash as int init strings.indexOf($rest, "/");
    if ($slash >= 0) {
        $authority = $rest[..$slash];
    }
    if (strings.contains($authority, "@")) {
        return "a registry base URL takes no user information (user@)";
    }
    if ($authority == "" or strings.startsWith($authority, ":")) {
        return "it names no host";
    }
    return "";
}

# isBlank reports whether a constraint is empty or only spaces and tabs.
func isBlank(c as string) {
    return strings.trim($c) == "";
}

# emptyProblem is the refusal of an empty constraint, worded as the registry
# words it (server specification 2.4). `constraint.j` still reads `""` as `*`,
# for a constraint that was left out (a registry record from before the rule, an
# old tag's manifest); written in a manifest it is a placeholder or a slip, and
# read as `*` it would admit every future major version.
func emptyProblem(table as string, name as string) {
    return "[" + $table + "] " + $name + ": empty version constraint for " + $name +
        " in [" + $table + "]: write \"*\" for any version";
}

# isDeckName reports whether a name is a scoped, valid deck name.
func isDeckName(name as string) {
    return deckname.isScoped($name) and deckname.isValid($name);
}

# constraintProblems is one line per dependency in deps whose name is not a deck
# name or whose constraint is outside the grammar. `table` names the manifest
# table, so the user can find the line.
func constraintProblems(table as string, deps as list of manifest.Dependency) {
    def out as list of string init [];
    for (def dep in $deps) {
        if (not isDeckName($dep.name)) {
            $out[] = "[" + $table + "] " + $dep.name + ": not a valid deck name";
        } elseif (isBlank($dep.constraint)) {
            $out[] = emptyProblem($table, $dep.name);
        } elseif (not constraint.isValidConstraint($dep.constraint)) {
            $out[] = "[" + $table + "] " + $dep.name + " = \"" + $dep.constraint +
                "\": not a valid constraint";
        }
    }
    return $out;
}
