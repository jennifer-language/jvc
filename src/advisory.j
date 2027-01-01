# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2027 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.1

/**
 * Security advisories as a registry serves them (server specification 5.8):
 * reading the reply of `GET /advisories`, and deciding whether a version is
 * affected. Pure; `registry.fetchAdvisories` makes the request.
 *
 * A reply that cannot be read throws rather than leaving an advisory out: what
 * is left out would read as "not affected".
 * @module advisory
 * @example
 * import "./advisory.j" as advisory;
 * for (def a in advisory.parse($body, "@acme/tool")) {
 *     if (advisory.affects($a, "1.2.0")) { io.printf("%s\n", $a.id); }
 * }
 */

use json;
use strings;
use convert;
import "./constraint.j" as constraint;
import "./deckname.j" as deckname;

/** The most advisories one deck may have. */
export def const MAX_ADVISORIES as int init 1000;
/** The most version ranges one advisory may name. */
export def const MAX_RANGES as int init 64;
/** The longest field read, in characters. */
export def const MAX_TEXT as int init 2048;

/**
 * One security advisory of a deck. Every text is untrusted.
 * @field id {string} its id, e.g. `GHSA-9hpw-685q-356f`
 * @field cve {string} its CVE id, "" when it has none
 * @field severity {string} `low`, `medium`, `high`, `critical`, or "" when unrated
 * @field summary {string} one line on what is wrong
 * @field url {string} its web page, "" when it has none
 * @field affected {list of string} the vulnerable versions: in any of these
 *     ranges, each one or more comparisons separated by commas
 * @field patched {string} the patched versions as stated, "" when not
 */
export def struct Advisory {
    id as string,
    cve as string,
    severity as string,
    summary as string,
    url as string,
    affected as list of string,
    patched as string
};

func unreadable(what as string) {
    return Error{
        kind: "registry",
        message: "the registry's advisories are unreadable: " + $what,
        file: "",
        line: 0,
        col: 0
    };
}

func tooMany(what as string) {
    return Error{
        kind: "limit",
        message: "the registry's advisories hold " + $what,
        file: "",
        line: 0,
        col: 0
    };
}

# textAt reads a string member; an absent one is "" unless it is required.
func textAt(doc as json.Value, pointer as string, required as bool) {
    if (not json.has($doc, $pointer)) {
        if ($required) {
            throw unreadable("no " + $pointer);
        }
        return "";
    }
    if (not (json.typeOf($doc, $pointer) == "string")) {
        throw unreadable($pointer + " is not a string");
    }
    def text as string init json.asString($doc, $pointer);
    if (len($text) > MAX_TEXT) {
        throw tooMany("a text longer than " + convert.toString(MAX_TEXT) + " characters");
    }
    return $text;
}

# rangesAt reads the list of ranges, each checked against the grammar.
func rangesAt(doc as json.Value, pointer as string) {
    if (not json.has($doc, $pointer) or not (json.typeOf($doc, $pointer) == "list") or
        json.length($doc, $pointer) == 0) {
        throw unreadable($pointer + " is not a list of version ranges");
    }
    if (json.length($doc, $pointer) > MAX_RANGES) {
        throw tooMany("more than " + convert.toString(MAX_RANGES) + " version ranges");
    }
    def out as list of string init [];
    for (def i in 0..json.length($doc, $pointer)) {
        def range as string init textAt($doc, $pointer + "/" + convert.toString($i), true);
        for (def part in strings.split($range, ",")) {
            # An empty part would be a wildcard to `constraint`.
            if (strings.trim($part) == "" or not constraint.isValidConstraint($part)) {
                throw unreadable("the version range \"" + $range + "\"");
            }
        }
        $out[] = $range;
    }
    return $out;
}

/**
 * Parse the reply of `GET /advisories` for one deck.
 * @param body {string} the JSON response body
 * @param name {string} the deck asked about; a reply about another is refused
 * @return {list of Advisory} the advisories, in the registry's order
 * @throws {Error} kind `registry` for a reply that is not one, kind "limit" for
 *     one past a cap
 */
export func parse(body as string, name as string) as list of Advisory {
    def doc as json.Value init json.map();
    try {
        $doc = json.decode($body);
    } catch (err) {
        if ($err.kind == "limit") {
            throw $err;
        }
        throw unreadable("not JSON");
    }
    if (not (json.typeOf($doc, "") == "map") or
        not (deckname.fold(textAt($doc, "/name", true)) == deckname.fold($name))) {
        throw unreadable("not an answer about " + $name);
    }
    if (not json.has($doc, "/advisories") or not (json.typeOf($doc, "/advisories") == "list")) {
        throw unreadable("no list of advisories");
    }
    if (json.length($doc, "/advisories") > MAX_ADVISORIES) {
        throw tooMany("more than " + convert.toString(MAX_ADVISORIES) + " entries");
    }
    def out as list of Advisory init [];
    for (def i in 0..json.length($doc, "/advisories")) {
        def p as string init "/advisories/" + convert.toString($i);
        $out[] = Advisory{
            id: textAt($doc, $p + "/id", true),
            cve: textAt($doc, $p + "/cve", false),
            severity: textAt($doc, $p + "/severity", false),
            summary: textAt($doc, $p + "/summary", false),
            url: textAt($doc, $p + "/url", false),
            affected: rangesAt($doc, $p + "/affected"),
            patched: textAt($doc, $p + "/patched", false)
        };
    }
    return $out;
}

/**
 * Whether an advisory affects a version: the version lies in one of its ranges
 * by SemVer precedence alone (`constraint.covers`), so a prerelease of a
 * vulnerable version counts without an opt-in.
 * @param a {Advisory} the advisory
 * @param version {string} the version
 * @return {bool} true when it is affected
 */
export func affects(a as Advisory, version as string) as bool {
    for (def range in $a.affected) {
        def inside as bool init true;
        for (def part in strings.split($range, ",")) {
            if (not constraint.covers($version, $part)) {
                $inside = false;
                break;
            }
        }
        if ($inside) {
            return true;
        }
    }
    return false;
}

/**
 * The advisories of a list that affect a version.
 * @param all {list of Advisory} a deck's advisories
 * @param version {string} the version
 * @return {list of Advisory} those affecting it, in the same order
 */
export func affecting(all as list of Advisory, version as string) as list of Advisory {
    def out as list of Advisory init [];
    for (def a in $all) {
        if (affects($a, $version)) {
            $out[] = $a;
        }
    }
    return $out;
}

/**
 * An advisory on one line: `GHSA-... (CVE-...) [high] what is wrong`.
 * @param a {Advisory} the advisory
 * @return {string} the line
 */
export func headline(a as Advisory) as string {
    def out as string init $a.id;
    if (not ($a.cve == "")) {
        $out = $out + " (" + $a.cve + ")";
    }
    if (not ($a.severity == "")) {
        $out = $out + " [" + $a.severity + "]";
    }
    # A line break in a summary would let it forge a line of the report.
    return strings.trim($out + " " + strings.replace($a.summary, "\n", " "));
}
