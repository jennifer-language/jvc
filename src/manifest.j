# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * The deck manifest: the file that declares a deck's identity and its
 * dependencies. Its parts: package metadata and version (`[package]`), the
 * Jennifer engines that can run it (`[engines]`), the runtime requirements
 * (`[decks]`), the development-only requirements (`[dev-decks]`), the decks it
 * conflicts with (`[conflicts]`), git URLs for decks not taken from a registry
 * (`[sources]`), and the registry each scope resolves at (`[registries]`).
 *
 * Three encodings are supported, chosen by file extension: `deck.toml` (TOML,
 * Jennifer's native config format), `deck.yaml` / `deck.yml`, and `deck.json`,
 * all decoded to and encoded from the same `Manifest` value. A dependency or
 * conflict binds a deck name to a version constraint (see the `constraint`
 * module for the grammar). The resolved, installed set is pinned in a
 * separate `camcorder.lock` (written by the CLI).
 * Pure Jennifer over `toml` / `yaml` / `json` / `fs`.
 * @module manifest
 * @example
 * import "./manifest.j" as manifest;
 * def m as manifest.Manifest init manifest.load("deck.toml");
 * def m2 as manifest.Manifest init manifest.addDependency($m, "@acme/ansi", "^1.2.0");
 * manifest.save($m2, "deck.toml");
 */

use toml;
use yaml;
use json;
use fs;
use strings;
use convert;
use maps;
use lists;
import "./deckname.j" as deckname;

# The supported manifest filenames. `.yaml` and `.yml` are the same YAML
# encoding.
def const MANIFEST_TOML as string init "deck.toml";
def const MANIFEST_YAML as string init "deck.yaml";
def const MANIFEST_YML as string init "deck.yml";
def const MANIFEST_JSON as string init "deck.json";

/**
 * Package metadata plus the deck's own version: the `[package]` table.
 * @field name {string} the deck's name (`@scope/deck`; a bare name for an app)
 * @field version {string} the deck's own version
 * @field description {string} a one-line summary ("" when absent)
 * @field license {string} an SPDX license id ("" when absent)
 * @field urls {map of string to string} project URLs; "deck" required, others optional
 * @field authors {list of string} the author names / emails (empty when absent)
 * @field keywords {list of string} search keywords (empty when absent)
 * @field capabilities {list of string} host capabilities the deck's code needs (net / exec / sql)
 * @field bin {string} the entry script this package exposes as a command ("" for none)
 * @field binDir {string} where a project writes vendored commands ("" -> "bin")
 */
export def struct Package {
    name as string,
    version as string,
    description as string,
    license as string,
    urls as map of string to string,
    authors as list of string,
    keywords as list of string,
    capabilities as list of string,
    bin as string,
    binDir as string
};

/**
 * One name/version binding. In the `[decks]` / `[dev-decks]` / `[conflicts]`
 * tables `name` is a deck and `constraint` is a version constraint ("^1.2.0");
 * in `[engines]` `name` is a Jennifer engine ("jennifer" / "jennifer-tiny") and
 * `constraint` is the interpreter version range.
 * @field name {string} the deck or engine name
 * @field constraint {string} the version constraint
 */
export def struct Dependency {
    name as string,
    constraint as string
};

/**
 * A decoded deck manifest, one field per table. Each list keeps its document's
 * order.
 * @field pkg {Package} the package metadata and version
 * @field engines {list of Dependency} the Jennifer engine version ranges that can run this deck
 * @field decks {list of Dependency} the runtime requirements
 * @field devDecks {list of Dependency} the development-only requirements
 * @field conflicts {list of Dependency} the decks (and version ranges) this deck conflicts with
 * @field sources {list of Dependency} per-deck source overrides (deck -> git URL)
 * @field registries {list of Dependency} scope pattern -> registry URL (see `[registries]`)
 */
export def struct Manifest {
    pkg as Package,
    engines as list of Dependency,
    decks as list of Dependency,
    devDecks as list of Dependency,
    conflicts as list of Dependency,
    sources as list of Dependency,
    registries as list of Dependency
};

/**
 * Build an empty manifest for a new deck: the given name and version, no other
 * metadata, and no requirements.
 * @param name {string} the deck name
 * @param version {string} the initial version
 * @return {Manifest} a fresh manifest with empty sections
 */
export func empty(name as string, version as string) as Manifest {
    def noStrings as list of string init [];
    def noUrls as map of string to string init {};
    def pkg as Package init Package{
        name: $name,
        version: $version,
        description: "",
        license: "",
        urls: $noUrls,
        authors: $noStrings,
        keywords: $noStrings,
        capabilities: $noStrings,
        bin: "",
        binDir: ""
    };
    def noDeps as list of Dependency init [];
    return Manifest{
        pkg: $pkg,
        engines: $noDeps,
        decks: $noDeps,
        devDecks: $noDeps,
        conflicts: $noDeps,
        sources: $noDeps,
        registries: $noDeps
    };
}

# raise throws a manifest-kind Error with a message.
func raise(message as string) {
    throw Error{kind: "manifest", message: $message, file: "", line: 0, col: 0};
}

/**
 * The deepest nesting a manifest document may have. A manifest arrives from
 * git tags and archives, so it is decoded under caps far below the decoders'
 * defaults; a real one nests three or four levels.
 */
export def const MAX_DEPTH as int init 32;

/** The most nodes a manifest document may have. */
export def const MAX_NODES as int init 100000;

# The kinds a catch here never rewraps as "manifest": a reached cap, a timeout,
# a closed stream and a cancelled task mean the same whoever reports them.
def const GENERIC_KINDS as list of string init ["limit", "timeout", "closed", "cancelled"];

# passGeneric rethrows an error of a generic kind unchanged, and returns for any
# other, which the caller then reports as its own.
func passGeneric(err as Error) {
    if (lists.contains(GENERIC_KINDS, $err.kind)) {
        throw $err;
    }
}

# ptrEscape encodes a name as one JSON Pointer reference token (RFC 6901:
# "~" -> "~0", "/" -> "~1"), so a scoped dependency key such as
# "@jennifer/routeros" is addressed as a single key rather than a nested path.
# toml / yaml / json navigation is JSON-Pointer based; the on-disk key stays the real
# "@jennifer/routeros".
func ptrEscape(token as string) {
    def out as string init strings.replace($token, "~", "~0");
    return strings.replace($out, "/", "~1");
}

# --- decoding, shared by the three formats -----------------------------------

# typeName describes a decoded node type (as `typeOf` reports it) for an error.
func typeName(t as string) {
    if ($t == "map") {
        return "a table";
    }
    if ($t == "list") {
        return "an array";
    }
    if ($t == "int") {
        return "an integer";
    }
    if ($t == "null") {
        return "nothing (null)";
    }
    return "a " + $t;
}

# expectType raises a manifest error naming the field when a decoded node is not
# of the type the schema wants, instead of the decoder's bare "node is a float,
# not a string". A number where a string belongs is nearly always an unquoted
# version, which TOML and YAML read as a float, so that case says to quote it.
func expectType(actual as string, wanted as string, where as string) {
    if ($actual == $wanted) {
        return;
    }
    def hint as string init "";
    if ($wanted == "string" and ($actual == "float" or $actual == "int")) {
        $hint = " (quote it: an unquoted 1.10 reads as the number 1.1)";
    }
    raise($where + ": expected " + typeName($wanted) + ", found " +
        typeName($actual) + $hint);
}

# expectDocument raises a manifest error unless a decoded document is a table.
# A YAML scalar or a JSON array is valid syntax, and every lookup in it misses,
# so unchecked it reads as an empty manifest and a git tag carrying one is
# reported as declaring the name "". An empty document (null) stays an empty
# manifest.
func expectDocument(actual as string) {
    if ($actual == "null") {
        return;
    }
    expectType($actual, "map", "the manifest");
}

# DECK_TABLES are the tables keyed by deck name, whose keys are folded.
def const DECK_TABLES as list of string init ["decks", "dev-decks", "conflicts", "sources"];

# FOLDED_TABLES are every table whose keys are folded at parse: the deck tables,
# plus `[registries]`, whose keys are scope patterns and fold like the names
# they match. `[engines]` keys keep their spelling, but lookups (`sameName`)
# compare them case-insensitively like every other key.
def const FOLDED_TABLES as list of string init [
    "decks",
    "dev-decks",
    "conflicts",
    "sources",
    "registries"
];

# isDeckTable reports whether a table's keys are deck names.
func isDeckTable(table as string) {
    for (def t in DECK_TABLES) {
        if ($t == $table) {
            return true;
        }
    }
    return false;
}

# isFoldedTable reports whether a table's keys are folded at parse.
func isFoldedTable(table as string) {
    for (def t in FOLDED_TABLES) {
        if ($t == $table) {
            return true;
        }
    }
    return false;
}

# buildDeps turns a table's keys and values, in document order, into a
# Dependency list. Keys of a deck table, and of `[registries]` (scope patterns,
# compared folded by `scopemap.registryFor`), are folded, because everything
# downstream (the resolver, the lockfile, the registry's answers) compares
# folded names. Two keys that fold to one are an error, not a silent pick, in
# every table, `[engines]` included, though its keys keep their spelling.
func buildDeps(table as string, keys as list of string, values as list of string) {
    def out as list of Dependency init [];
    def fold as bool init isFoldedTable($table);
    def what as string init "deck";
    def why as string init "deck names are case-insensitive";
    if (not isDeckTable($table)) {
        $what = "scope pattern";
        $why = "scope patterns are case-insensitive";
    }
    if ($table == "engines") {
        $what = "engine";
        $why = "engine names are compared case-insensitively";
    }
    def firstKey as map of string to string init {};
    for (def i as int init 0; $i < len($keys); $i = $i + 1) {
        def name as string init $keys[$i];
        # `[engines]` keeps the author's spelling but is looked up folded
        # (`sameName`), so two spellings of one engine are as ambiguous there.
        def key as string init deckname.fold($name);
        if ($fold) {
            $name = $key;
        }
        if (maps.has($firstKey, $key)) {
            raise("[" + $table + "] names one " + $what + " twice: \"" +
                $firstKey[$key] + "\" and \"" + $keys[$i] + "\" (" + $why + "); keep one");
        }
        $firstKey[$key] = $keys[$i];
        $out[] = Dependency{name: $name, constraint: $values[$i]};
    }
    return $out;
}

# fieldWhere names a package field for an error, as the author would find it.
# The urls table is named by its header, `[package.urls]`.
func fieldWhere(pointer as string) {
    if ($pointer == "/package/urls") {
        return "[package.urls]";
    }
    if (strings.startsWith($pointer, "/package/")) {
        return "[package] " + $pointer[len("/package/")..len($pointer)];
    }
    return $pointer[1..len($pointer)];
}

/**
 * Determine a manifest's encoding from its filename extension: ".toml" -> "toml",
 * ".yaml" / ".yml" -> "yaml", ".json" -> "json". Any other extension is an error.
 * @param path {string} the manifest path
 * @return {string} the format id, "toml", "yaml", or "json"
 * @throws {Error} kind "manifest" for an unsupported or unknown extension
 */
export func detectFormat(path as string) as string {
    if (strings.endsWith($path, ".toml")) {
        return "toml";
    }
    if (strings.endsWith($path, ".yaml") or strings.endsWith($path, ".yml")) {
        return "yaml";
    }
    if (strings.endsWith($path, ".json")) {
        return "json";
    }
    raise("unknown manifest format (want .toml, .yaml, or .json): " + $path);
}

# --- TOML decoding ----------------------------------------------------------

# tomlPkgStr reads a package string field from [package], "" when absent.
func tomlPkgStr(doc as toml.Value, field as string) {
    def ptr as string init "/package/" + $field;
    if (not toml.has($doc, $ptr)) {
        return "";
    }
    expectType(toml.typeOf($doc, $ptr), "string", fieldWhere($ptr));
    return toml.asString($doc, $ptr);
}

# tomlStrList reads a string list field from [package].
func tomlStrList(doc as toml.Value, field as string) {
    def out as list of string init [];
    def ptr as string init "/package/" + $field;
    if (toml.has($doc, $ptr)) {
        expectType(toml.typeOf($doc, $ptr), "list", fieldWhere($ptr));
        for (def i as int init 0; $i < toml.length($doc, $ptr); $i = $i + 1) {
            def at as string init $ptr + "/" + convert.toString($i);
            expectType(toml.typeOf($doc, $at), "string", fieldWhere($ptr) + " entry");
            $out[] = toml.asString($doc, $at);
        }
    }
    return $out;
}

# tomlUrls reads the [package.urls] table (name -> url) into a map.
func tomlUrls(doc as toml.Value) {
    def out as map of string to string init {};
    def ptr as string init "/package/urls";
    if (toml.has($doc, $ptr)) {
        expectType(toml.typeOf($doc, $ptr), "map", fieldWhere($ptr));
        for (def key in toml.keys($doc, $ptr)) {
            def at as string init $ptr + "/" + ptrEscape($key);
            expectEntry(toml.typeOf($doc, $at), fieldWhere($ptr), $key);
            $out[$key] = toml.asString($doc, $at);
        }
    }
    return $out;
}

# tomlDeps reads a top-level table of name -> string into a Dependency list.
func tomlDeps(doc as toml.Value, table as string) {
    def keys as list of string init [];
    def values as list of string init [];
    def pointer as string init "/" + $table;
    if (toml.has($doc, $pointer)) {
        expectType(toml.typeOf($doc, $pointer), "map", "[" + $table + "]");
        for (def key in toml.keys($doc, $pointer)) {
            def at as string init $pointer + "/" + ptrEscape($key);
            expectEntry(toml.typeOf($doc, $at), "[" + $table + "]", $key);
            $keys[] = $key;
            $values[] = toml.asString($doc, $at);
        }
    }
    return buildDeps($table, $keys, $values);
}

# The fields `[package]` reads. One met as a TOML table's entry was written
# below that table's header, which is where TOML puts it.
def const PACKAGE_FIELDS as list of string init [
    "name",
    "version",
    "description",
    "license",
    "authors",
    "keywords",
    "capabilities",
    "bin",
    "bin-dir"
];

# expectEntry checks that a TOML table entry is a string, as expectType does.
# An entry named like a `[package]` field that is not a string (`capabilities =
# []` below `[package.urls]`) is that field in the wrong table, so the error
# says to move it rather than to change its type.
func expectEntry(actual as string, header as string, key as string) {
    if ($actual == "string" or not lists.contains(PACKAGE_FIELDS, $key)) {
        expectType($actual, "string", $header + " " + $key);
        return;
    }
    raise($header + " " + $key + ": expected a string, found " + typeName($actual) +
        "\n  `" + $key + "` is a [package] field: TOML puts a key in the table " +
        "whose header is above it, so move it above the " + $header + " line");
}

# The keys the top level of a manifest may not hold: everything `[package]`
# reads. The registry reads them from `[package]` only and refuses a manifest
# with one at the top level (server specification 7.0); a reader that took them
# from either place could read another deck than the one recorded.
def const TOP_LEVEL_REFUSED as list of string init [
    "name",
    "version",
    "description",
    "license",
    "urls",
    "authors",
    "keywords",
    "capabilities",
    "bin",
    "bin-dir"
];

# expectNoTopLevel raises a manifest error naming the first [package] field
# among a document's top-level keys.
func expectNoTopLevel(keys as list of string) {
    for (def field in TOP_LEVEL_REFUSED) {
        if (lists.contains($keys, $field)) {
            raise("`" + $field + "` is at the top level of the manifest; name, version, " +
                "description, license, urls, authors, keywords, capabilities, bin and " +
                "bin-dir belong in [package]");
        }
    }
}

# decodeToml decodes TOML text under the manifest caps, reporting a syntax
# error as a manifest error; a generic kind ("limit" for a cap) passes through.
func decodeToml(text as string) {
    try {
        return toml.decodeWith($text, toml.DecodeOptions{maxDepth: MAX_DEPTH, maxNodes: MAX_NODES});
    } catch (e) {
        passGeneric($e);
        raise("not valid TOML: " + $e.message);
    }
}

# parseToml decodes a TOML manifest document into a Manifest.
func parseToml(text as string) {
    def doc as toml.Value init decodeToml($text);
    expectDocument(toml.typeOf($doc, ""));
    if (toml.typeOf($doc, "") == "map") {
        expectNoTopLevel(toml.keys($doc, ""));
    }
    def pkg as Package init Package{
        name: tomlPkgStr($doc, "name"),
        version: tomlPkgStr($doc, "version"),
        description: tomlPkgStr($doc, "description"),
        license: tomlPkgStr($doc, "license"),
        urls: tomlUrls($doc),
        authors: tomlStrList($doc, "authors"),
        keywords: tomlStrList($doc, "keywords"),
        capabilities: tomlStrList($doc, "capabilities"),
        bin: tomlPkgStr($doc, "bin"),
        binDir: tomlPkgStr($doc, "bin-dir")
    };
    return Manifest{
        pkg: $pkg,
        engines: tomlDeps($doc, "engines"),
        decks: tomlDeps($doc, "decks"),
        devDecks: tomlDeps($doc, "dev-decks"),
        conflicts: tomlDeps($doc, "conflicts"),
        sources: tomlDeps($doc, "sources"),
        registries: tomlDeps($doc, "registries")
    };
}

# --- YAML decoding ----------------------------------------------------------

# yamlPkgStr reads a package string field from `package:`, "" when absent.
func yamlPkgStr(doc as yaml.Value, field as string) {
    def ptr as string init "/package/" + $field;
    if (not yaml.has($doc, $ptr)) {
        return "";
    }
    expectType(yaml.typeOf($doc, $ptr), "string", fieldWhere($ptr));
    return yaml.asString($doc, $ptr);
}

# yamlStrList reads a string list field from `package:`.
func yamlStrList(doc as yaml.Value, field as string) {
    def out as list of string init [];
    def ptr as string init "/package/" + $field;
    if (yaml.has($doc, $ptr)) {
        expectType(yaml.typeOf($doc, $ptr), "list", fieldWhere($ptr));
        for (def i as int init 0; $i < yaml.length($doc, $ptr); $i = $i + 1) {
            def at as string init $ptr + "/" + convert.toString($i);
            expectType(yaml.typeOf($doc, $at), "string", fieldWhere($ptr) + " entry");
            $out[] = yaml.asString($doc, $at);
        }
    }
    return $out;
}

# yamlUrls reads the `package.urls` mapping (name -> url) into a map.
func yamlUrls(doc as yaml.Value) {
    def out as map of string to string init {};
    def ptr as string init "/package/urls";
    if (yaml.has($doc, $ptr)) {
        expectType(yaml.typeOf($doc, $ptr), "map", fieldWhere($ptr));
        for (def key in yaml.keys($doc, $ptr)) {
            def at as string init $ptr + "/" + ptrEscape($key);
            expectType(yaml.typeOf($doc, $at), "string", fieldWhere($ptr) + " " + $key);
            $out[$key] = yaml.asString($doc, $at);
        }
    }
    return $out;
}

# yamlDeps reads a top-level mapping of name -> string into a Dependency list.
func yamlDeps(doc as yaml.Value, table as string) {
    def keys as list of string init [];
    def values as list of string init [];
    def pointer as string init "/" + $table;
    if (yaml.has($doc, $pointer)) {
        expectType(yaml.typeOf($doc, $pointer), "map", "[" + $table + "]");
        for (def key in yaml.keys($doc, $pointer)) {
            def at as string init $pointer + "/" + ptrEscape($key);
            expectType(yaml.typeOf($doc, $at), "string", "[" + $table + "] " + $key);
            $keys[] = $key;
            $values[] = yaml.asString($doc, $at);
        }
    }
    return buildDeps($table, $keys, $values);
}

# decodeYaml decodes YAML text under the manifest caps, reporting a syntax
# error as a manifest error; a generic kind ("limit" for a cap) passes through.
func decodeYaml(text as string) {
    try {
        return yaml.decodeWith($text, yaml.DecodeOptions{maxDepth: MAX_DEPTH, maxNodes: MAX_NODES});
    } catch (e) {
        passGeneric($e);
        raise("not valid YAML: " + $e.message);
    }
}

# parseYaml decodes a YAML manifest document into a Manifest.
func parseYaml(text as string) {
    def doc as yaml.Value init decodeYaml($text);
    expectDocument(yaml.typeOf($doc, ""));
    if (yaml.typeOf($doc, "") == "map") {
        expectNoTopLevel(yaml.keys($doc, ""));
    }
    def pkg as Package init Package{
        name: yamlPkgStr($doc, "name"),
        version: yamlPkgStr($doc, "version"),
        description: yamlPkgStr($doc, "description"),
        license: yamlPkgStr($doc, "license"),
        urls: yamlUrls($doc),
        authors: yamlStrList($doc, "authors"),
        keywords: yamlStrList($doc, "keywords"),
        capabilities: yamlStrList($doc, "capabilities"),
        bin: yamlPkgStr($doc, "bin"),
        binDir: yamlPkgStr($doc, "bin-dir")
    };
    return Manifest{
        pkg: $pkg,
        engines: yamlDeps($doc, "engines"),
        decks: yamlDeps($doc, "decks"),
        devDecks: yamlDeps($doc, "dev-decks"),
        conflicts: yamlDeps($doc, "conflicts"),
        sources: yamlDeps($doc, "sources"),
        registries: yamlDeps($doc, "registries")
    };
}

# --- JSON decoding ----------------------------------------------------------

# jsonPkgStr reads a package string field from "package", "" when absent.
func jsonPkgStr(doc as json.Value, field as string) {
    def ptr as string init "/package/" + $field;
    if (not json.has($doc, $ptr)) {
        return "";
    }
    expectType(json.typeOf($doc, $ptr), "string", fieldWhere($ptr));
    return json.asString($doc, $ptr);
}

# jsonStrList reads a string list field from "package".
func jsonStrList(doc as json.Value, field as string) {
    def out as list of string init [];
    def ptr as string init "/package/" + $field;
    if (json.has($doc, $ptr)) {
        expectType(json.typeOf($doc, $ptr), "list", fieldWhere($ptr));
        for (def i as int init 0; $i < json.length($doc, $ptr); $i = $i + 1) {
            def at as string init $ptr + "/" + convert.toString($i);
            expectType(json.typeOf($doc, $at), "string", fieldWhere($ptr) + " entry");
            $out[] = json.asString($doc, $at);
        }
    }
    return $out;
}

# jsonUrls reads the "package.urls" object (name -> url) into a map.
func jsonUrls(doc as json.Value) {
    def out as map of string to string init {};
    def ptr as string init "/package/urls";
    if (json.has($doc, $ptr)) {
        expectType(json.typeOf($doc, $ptr), "map", fieldWhere($ptr));
        for (def key in json.keys($doc, $ptr)) {
            def at as string init $ptr + "/" + ptrEscape($key);
            expectType(json.typeOf($doc, $at), "string", fieldWhere($ptr) + " " + $key);
            $out[$key] = json.asString($doc, $at);
        }
    }
    return $out;
}

# jsonDeps reads a top-level object of name -> string into a Dependency list.
func jsonDeps(doc as json.Value, table as string) {
    def keys as list of string init [];
    def values as list of string init [];
    def pointer as string init "/" + $table;
    if (json.has($doc, $pointer)) {
        expectType(json.typeOf($doc, $pointer), "map", "[" + $table + "]");
        for (def key in json.keys($doc, $pointer)) {
            def at as string init $pointer + "/" + ptrEscape($key);
            expectType(json.typeOf($doc, $at), "string", "[" + $table + "] " + $key);
            $keys[] = $key;
            $values[] = json.asString($doc, $at);
        }
    }
    return buildDeps($table, $keys, $values);
}

# decodeJson decodes JSON text under the manifest caps, reporting a syntax
# error as a manifest error; a generic kind ("limit" for a cap) passes through.
func decodeJson(text as string) {
    try {
        return json.decodeWith($text, json.DecodeOptions{maxDepth: MAX_DEPTH, maxNodes: MAX_NODES});
    } catch (e) {
        passGeneric($e);
        raise("not valid JSON: " + $e.message);
    }
}

# parseJson decodes a JSON manifest document into a Manifest.
func parseJson(text as string) {
    def doc as json.Value init decodeJson($text);
    expectDocument(json.typeOf($doc, ""));
    if (json.typeOf($doc, "") == "map") {
        expectNoTopLevel(json.keys($doc, ""));
    }
    def pkg as Package init Package{
        name: jsonPkgStr($doc, "name"),
        version: jsonPkgStr($doc, "version"),
        description: jsonPkgStr($doc, "description"),
        license: jsonPkgStr($doc, "license"),
        urls: jsonUrls($doc),
        authors: jsonStrList($doc, "authors"),
        keywords: jsonStrList($doc, "keywords"),
        capabilities: jsonStrList($doc, "capabilities"),
        bin: jsonPkgStr($doc, "bin"),
        binDir: jsonPkgStr($doc, "bin-dir")
    };
    return Manifest{
        pkg: $pkg,
        engines: jsonDeps($doc, "engines"),
        decks: jsonDeps($doc, "decks"),
        devDecks: jsonDeps($doc, "dev-decks"),
        conflicts: jsonDeps($doc, "conflicts"),
        sources: jsonDeps($doc, "sources"),
        registries: jsonDeps($doc, "registries")
    };
}

/**
 * Decode manifest text in the named format ("toml", "yaml", or "json") into a
 * Manifest.
 *
 * Every failure is a kind "manifest" error naming what is wrong and where: a
 * syntax error, a field of the wrong type (an unquoted `version = 1.0`, a
 * string where `authors` wants an array, an inline table where a constraint
 * belongs, a document that is not a table), a `[package]` field at the top
 * level (`name = "x"` above `[package]`), or two keys in one table that name
 * the same deck, engine or scope pattern once folded.
 * The keys of `[decks]`, `[dev-decks]`, `[conflicts]`, `[sources]` and
 * `[registries]` come back folded (`deckname.fold`), since a deck name, and so
 * a scope pattern, is case-insensitive. `[engines]` keys are kept as written.
 * @param text {string} the manifest source text
 * @param format {string} the encoding, "toml", "yaml", or "json"
 * @return {Manifest} the decoded manifest
 * @throws {Error} kind "manifest" for any of those, or an unknown format
 */
export func parse(text as string, format as string) as Manifest {
    if ($format == "toml") {
        return parseToml($text);
    }
    if ($format == "yaml") {
        return parseYaml($text);
    }
    if ($format == "json") {
        return parseJson($text);
    }
    raise("unknown manifest format: " + $format);
}

# --- TOML encoding ----------------------------------------------------------

# tomlSetStrList sets a TOML string array at pointer from a Jennifer list.
func tomlSetStrList(doc as toml.Value, pointer as string, values as list of string) {
    def out as toml.Value init toml.set($doc, $pointer, toml.list());
    for (def v in $values) {
        $out = toml.append($out, $pointer, $v);
    }
    return $out;
}

# tomlSetDeps writes a Dependency list as a TOML table at pointer.
func tomlSetDeps(doc as toml.Value, pointer as string, deps as list of Dependency) {
    def out as toml.Value init toml.set($doc, $pointer, toml.map());
    for (def dep in $deps) {
        $out = toml.set($out, $pointer + "/" + ptrEscape($dep.name), $dep.constraint);
    }
    return $out;
}

# tomlSetUrls writes a urls map as a TOML table at pointer.
func tomlSetUrls(doc as toml.Value, pointer as string, urls as map of string to string) {
    def out as toml.Value init toml.set($doc, $pointer, toml.map());
    for (def key in $urls) {
        $out = toml.set($out, $pointer + "/" + ptrEscape($key), $urls[$key]);
    }
    return $out;
}

# encodeToml renders a Manifest as pretty TOML.
func encodeToml(m as Manifest) {
    def doc as toml.Value init toml.map();
    $doc = toml.set($doc, "/package", toml.map());
    $doc = toml.set($doc, "/package/name", $m.pkg.name);
    $doc = toml.set($doc, "/package/version", $m.pkg.version);
    $doc = toml.set($doc, "/package/description", $m.pkg.description);
    $doc = toml.set($doc, "/package/license", $m.pkg.license);
    $doc = tomlSetUrls($doc, "/package/urls", $m.pkg.urls);
    $doc = tomlSetStrList($doc, "/package/authors", $m.pkg.authors);
    $doc = tomlSetStrList($doc, "/package/keywords", $m.pkg.keywords);
    $doc = tomlSetStrList($doc, "/package/capabilities", $m.pkg.capabilities);
    $doc = toml.set($doc, "/package/bin", $m.pkg.bin);
    $doc = toml.set($doc, "/package/bin-dir", $m.pkg.binDir);
    $doc = tomlSetDeps($doc, "/engines", $m.engines);
    $doc = tomlSetDeps($doc, "/decks", $m.decks);
    $doc = tomlSetDeps($doc, "/dev-decks", $m.devDecks);
    $doc = tomlSetDeps($doc, "/conflicts", $m.conflicts);
    $doc = tomlSetDeps($doc, "/sources", $m.sources);
    $doc = tomlSetDeps($doc, "/registries", $m.registries);
    return toml.encodePretty($doc);
}

# --- YAML encoding ----------------------------------------------------------

# yamlSetStrList sets a YAML string sequence at pointer from a Jennifer list.
func yamlSetStrList(doc as yaml.Value, pointer as string, values as list of string) {
    def out as yaml.Value init yaml.set($doc, $pointer, yaml.list());
    for (def v in $values) {
        $out = yaml.append($out, $pointer, $v);
    }
    return $out;
}

# yamlSetDeps writes a Dependency list as a YAML mapping at pointer.
func yamlSetDeps(doc as yaml.Value, pointer as string, deps as list of Dependency) {
    def out as yaml.Value init yaml.set($doc, $pointer, yaml.map());
    for (def dep in $deps) {
        $out = yaml.set($out, $pointer + "/" + ptrEscape($dep.name), $dep.constraint);
    }
    return $out;
}

# yamlSetUrls writes a urls map as a YAML mapping at pointer.
func yamlSetUrls(doc as yaml.Value, pointer as string, urls as map of string to string) {
    def out as yaml.Value init yaml.set($doc, $pointer, yaml.map());
    for (def key in $urls) {
        $out = yaml.set($out, $pointer + "/" + ptrEscape($key), $urls[$key]);
    }
    return $out;
}

# encodeYaml renders a Manifest as readable block-style YAML.
func encodeYaml(m as Manifest) {
    def doc as yaml.Value init yaml.map();
    $doc = yaml.set($doc, "/package", yaml.map());
    $doc = yaml.set($doc, "/package/name", $m.pkg.name);
    $doc = yaml.set($doc, "/package/version", $m.pkg.version);
    $doc = yaml.set($doc, "/package/description", $m.pkg.description);
    $doc = yaml.set($doc, "/package/license", $m.pkg.license);
    $doc = yamlSetUrls($doc, "/package/urls", $m.pkg.urls);
    $doc = yamlSetStrList($doc, "/package/authors", $m.pkg.authors);
    $doc = yamlSetStrList($doc, "/package/keywords", $m.pkg.keywords);
    $doc = yamlSetStrList($doc, "/package/capabilities", $m.pkg.capabilities);
    $doc = yaml.set($doc, "/package/bin", $m.pkg.bin);
    $doc = yaml.set($doc, "/package/bin-dir", $m.pkg.binDir);
    $doc = yamlSetDeps($doc, "/engines", $m.engines);
    $doc = yamlSetDeps($doc, "/decks", $m.decks);
    $doc = yamlSetDeps($doc, "/dev-decks", $m.devDecks);
    $doc = yamlSetDeps($doc, "/conflicts", $m.conflicts);
    $doc = yamlSetDeps($doc, "/sources", $m.sources);
    $doc = yamlSetDeps($doc, "/registries", $m.registries);
    return yaml.encodePretty($doc);
}

# --- JSON encoding ----------------------------------------------------------

# jsonSetStrList sets a JSON string array at pointer from a Jennifer list.
func jsonSetStrList(doc as json.Value, pointer as string, values as list of string) {
    def out as json.Value init json.set($doc, $pointer, json.list());
    for (def v in $values) {
        $out = json.append($out, $pointer, $v);
    }
    return $out;
}

# jsonSetDeps writes a Dependency list as a JSON object at pointer.
func jsonSetDeps(doc as json.Value, pointer as string, deps as list of Dependency) {
    def out as json.Value init json.set($doc, $pointer, json.map());
    for (def dep in $deps) {
        $out = json.set($out, $pointer + "/" + ptrEscape($dep.name), $dep.constraint);
    }
    return $out;
}

# jsonSetUrls writes a urls map as a JSON object at pointer.
func jsonSetUrls(doc as json.Value, pointer as string, urls as map of string to string) {
    def out as json.Value init json.set($doc, $pointer, json.map());
    for (def key in $urls) {
        $out = json.set($out, $pointer + "/" + ptrEscape($key), $urls[$key]);
    }
    return $out;
}

# encodeJson renders a Manifest as pretty JSON.
func encodeJson(m as Manifest) {
    def doc as json.Value init json.map();
    $doc = json.set($doc, "/package", json.map());
    $doc = json.set($doc, "/package/name", $m.pkg.name);
    $doc = json.set($doc, "/package/version", $m.pkg.version);
    $doc = json.set($doc, "/package/description", $m.pkg.description);
    $doc = json.set($doc, "/package/license", $m.pkg.license);
    $doc = jsonSetUrls($doc, "/package/urls", $m.pkg.urls);
    $doc = jsonSetStrList($doc, "/package/authors", $m.pkg.authors);
    $doc = jsonSetStrList($doc, "/package/keywords", $m.pkg.keywords);
    $doc = jsonSetStrList($doc, "/package/capabilities", $m.pkg.capabilities);
    $doc = json.set($doc, "/package/bin", $m.pkg.bin);
    $doc = json.set($doc, "/package/bin-dir", $m.pkg.binDir);
    $doc = jsonSetDeps($doc, "/engines", $m.engines);
    $doc = jsonSetDeps($doc, "/decks", $m.decks);
    $doc = jsonSetDeps($doc, "/dev-decks", $m.devDecks);
    $doc = jsonSetDeps($doc, "/conflicts", $m.conflicts);
    $doc = jsonSetDeps($doc, "/sources", $m.sources);
    $doc = jsonSetDeps($doc, "/registries", $m.registries);
    return json.encodePretty($doc);
}

/**
 * Render a Manifest to text in the named format ("toml", "yaml", or "json").
 * Every form is pretty-printed for a human-editable file.
 * @param m {Manifest} the manifest to encode
 * @param format {string} the encoding, "toml", "yaml", or "json"
 * @return {string} the encoded manifest text
 * @throws {Error} kind "manifest" for an unknown format
 */
export func encode(m as Manifest, format as string) as string {
    if ($format == "toml") {
        return encodeToml($m);
    }
    if ($format == "yaml") {
        return encodeYaml($m);
    }
    if ($format == "json") {
        return encodeJson($m);
    }
    raise("unknown manifest format: " + $format);
}

/**
 * Load and decode a manifest from disk, picking the encoding from the path's
 * extension.
 * @param path {string} the manifest path (ending in .toml, .yaml, .yml, or .json)
 * @return {Manifest} the decoded manifest
 * @throws {Error} kind "manifest" for an unsupported format or bad content; the
 *     `fs` error when the file cannot be read
 */
export func load(path as string) as Manifest {
    def format as string init detectFormat($path);
    def text as string init fs.readString($path);
    try {
        return parse($text, $format);
    } catch (err) {
        named($path, $err);
    }
}

/**
 * Read only a manifest's `[registries]` table, for a command that needs the
 * scope mapping and nothing else of the project (`claim`, `query`, an app
 * install). A fault elsewhere in the file, such as a stray key below
 * `[package.urls]`, is not that command's business. A document that does not
 * decode, or a `[registries]` table that is malformed, still fails: the
 * mapping decides where a name and a credential are sent, so it is never
 * guessed.
 * @param path {string} the manifest path (ending in .toml, .yaml, .yml, or .json)
 * @return {list of Dependency} the `[registries]` entries, scope pattern to URL
 * @throws {Error} kind "manifest", naming the file, for an undecodable document
 *     or a bad `[registries]`; the `fs` error when the file cannot be read
 */
export func loadRegistries(path as string) as list of Dependency {
    def format as string init detectFormat($path);
    def text as string init fs.readString($path);
    try {
        return registriesOf($text, $format);
    } catch (err) {
        named($path, $err);
    }
}

# registriesOf decodes a document and reads its `[registries]` table alone.
func registriesOf(text as string, format as string) {
    if ($format == "toml") {
        def t as toml.Value init decodeToml($text);
        expectDocument(toml.typeOf($t, ""));
        return tomlDeps($t, "registries");
    }
    if ($format == "yaml") {
        def y as yaml.Value init decodeYaml($text);
        expectDocument(yaml.typeOf($y, ""));
        return yamlDeps($y, "registries");
    }
    if ($format == "json") {
        def j as json.Value init decodeJson($text);
        expectDocument(json.typeOf($j, ""));
        return jsonDeps($j, "registries");
    }
    raise("unknown manifest format: " + $format);
}

# named rethrows a manifest error with the file's path in front, since a
# command may read a manifest the user did not think of; any other error
# passes through as it is.
func named(path as string, err as Error) {
    if ($err.kind == "manifest") {
        raise($path + ": " + $err.message);
    }
    throw $err;
}

/**
 * Encode a manifest and write it to disk, picking the encoding from the path's
 * extension.
 * @param m {Manifest} the manifest to write
 * @param path {string} the destination path (ending in .toml, .yaml, .yml, or .json)
 * @throws {Error} kind "manifest" for an unsupported format; the `fs` error when
 *     the file cannot be written
 */
export func save(m as Manifest, path as string) as null {
    fs.writeString($path, encode($m, detectFormat($path)));
}

/**
 * The manifest filenames a deck directory may hold, in the order they are
 * looked for (spec section 1). The order decides nothing: a directory holding
 * more than one of them is an error.
 * @return {list of string} `deck.toml`, `deck.yaml`, `deck.yml`, `deck.json`
 */
export func manifestNames() as list of string {
    def names as list of string init [MANIFEST_TOML, MANIFEST_YAML, MANIFEST_YML, MANIFEST_JSON];
    return $names;
}

/**
 * Find the manifest in a directory: the one manifest present, or "" when none
 * exists. More than one is an error, not a silent preference.
 * @param dir {string} the directory to search (e.g. ".")
 * @return {string} the manifest path, or "" if none found
 * @throws {Error} kind "manifest" when more than one deck manifest exists
 */
export func findManifest(dir as string) as string {
    def present as list of string init [];
    for (def name in manifestNames()) {
        def p as string init $dir + "/" + $name;
        if (fs.exists($p)) {
            $present[] = $p;
        }
    }
    if (len($present) > 1) {
        def which as string init "";
        for (def p in $present) {
            if ($which == "") {
                $which = $p;
            } else {
                $which = $which + ", " + $p;
            }
        }
        raise("multiple deck manifests in " + $dir + " (" + $which + "); keep only one");
    }
    if (len($present) == 1) {
        return $present[0];
    }
    return "";
}

# --- dependency-list helpers ------------------------------------------------
#
# Names are matched folded (`deckname.fold`: trimmed, lowercased). Every key
# these tables hold is case-insensitive (a deck name, a scope pattern, an engine
# name), so `jvc add @acme/app` updates a hand-written `@Acme/App` instead of
# adding a second key the next parse would refuse.

# sameName reports whether two table keys name the same thing.
func sameName(a as string, b as string) {
    return deckname.fold($a) == deckname.fold($b);
}

/**
 * Report whether a Dependency list contains an entry with the given name,
 * compared folded (case-insensitively, ignoring surrounding space).
 * @param deps {list of Dependency} the list to inspect
 * @param name {string} the name to find
 * @return {bool} true when an entry with that name is present
 */
export func depListHas(deps as list of Dependency, name as string) as bool {
    for (def dep in $deps) {
        if (sameName($dep.name, $name)) {
            return true;
        }
    }
    return false;
}

/**
 * Return the constraint bound to a name in a Dependency list, or "" when the
 * name is absent. The name is compared folded.
 * @param deps {list of Dependency} the list to inspect
 * @param name {string} the name to find
 * @return {string} the bound value, or "" if absent
 */
export func depListGet(deps as list of Dependency, name as string) as string {
    for (def dep in $deps) {
        if (sameName($dep.name, $name)) {
            return $dep.constraint;
        }
    }
    return "";
}

/**
 * Return a new Dependency list with the name set to the given value: replaced
 * in place if present (keeping position, and taking the given spelling), else
 * appended. The name is compared folded. The input is not mutated.
 * @param deps {list of Dependency} the starting list
 * @param name {string} the name to set
 * @param constraint {string} the constraint or version to bind
 * @return {list of Dependency} a new list with the binding set
 */
export func depListSet(
    deps as list of Dependency,
    name as string,
    constraint as string) as list of Dependency {
    def out as list of Dependency init [];
    def replaced as bool init false;
    for (def dep in $deps) {
        if (sameName($dep.name, $name)) {
            $out[] = Dependency{name: $name, constraint: $constraint};
            $replaced = true;
        } else {
            $out[] = $dep;
        }
    }
    if (not $replaced) {
        $out[] = Dependency{name: $name, constraint: $constraint};
    }
    return $out;
}

/**
 * Return a new Dependency list with the named entry removed (unchanged if
 * absent). The name is compared folded. The input is not mutated.
 * @param deps {list of Dependency} the starting list
 * @param name {string} the name to remove
 * @return {list of Dependency} a new list without that entry
 */
export func depListRemove(deps as list of Dependency, name as string) as list of Dependency {
    def out as list of Dependency init [];
    for (def dep in $deps) {
        if (not sameName($dep.name, $name)) {
            $out[] = $dep;
        }
    }
    return $out;
}

# --- manifest-level dependency wrappers -------------------------------------

/**
 * Report whether the manifest declares a runtime requirement on the deck.
 * @param m {Manifest} the manifest to inspect
 * @param name {string} the deck name
 * @return {bool} true when a runtime dependency with that name is present
 */
export func hasDependency(m as Manifest, name as string) as bool {
    return depListHas($m.decks, $name);
}

/**
 * Return the constraint declared for a runtime requirement, or "" if absent.
 * @param m {Manifest} the manifest to inspect
 * @param name {string} the deck name
 * @return {string} the version constraint, or "" if absent
 */
export func getConstraint(m as Manifest, name as string) as string {
    return depListGet($m.decks, $name);
}

/**
 * Return a new manifest with a runtime requirement added or updated. The deck
 * name is stored folded, as a parsed manifest holds it.
 * @param m {Manifest} the starting manifest
 * @param name {string} the deck name
 * @param constraint {string} the version constraint
 * @return {Manifest} a new manifest with the requirement set
 */
export func addDependency(m as Manifest, name as string, constraint as string) as Manifest {
    def out as Manifest init $m;
    $out.decks = depListSet($m.decks, deckname.fold($name), $constraint);
    return $out;
}

/**
 * Return a new manifest with a runtime requirement removed.
 * @param m {Manifest} the starting manifest
 * @param name {string} the deck name to remove
 * @return {Manifest} a new manifest without that requirement
 */
export func removeDependency(m as Manifest, name as string) as Manifest {
    def out as Manifest init $m;
    $out.decks = depListRemove($m.decks, $name);
    return $out;
}

/**
 * Return a new manifest with a development-only requirement added or updated.
 * The deck name is stored folded.
 * @param m {Manifest} the starting manifest
 * @param name {string} the deck name
 * @param constraint {string} the version constraint
 * @return {Manifest} a new manifest with the dev requirement set
 */
export func addDevDependency(m as Manifest, name as string, constraint as string) as Manifest {
    def out as Manifest init $m;
    $out.devDecks = depListSet($m.devDecks, deckname.fold($name), $constraint);
    return $out;
}

/**
 * Return a new manifest with a development-only requirement removed.
 * @param m {Manifest} the starting manifest
 * @param name {string} the deck name to remove
 * @return {Manifest} a new manifest without that dev requirement
 */
export func removeDevDependency(m as Manifest, name as string) as Manifest {
    def out as Manifest init $m;
    $out.devDecks = depListRemove($m.devDecks, $name);
    return $out;
}

/**
 * Return a new manifest that conflicts with a deck over a version range (added
 * or updated). A conflict means the two decks cannot be installed together when
 * the other deck's version matches the constraint. The deck name is stored
 * folded.
 * @param m {Manifest} the starting manifest
 * @param name {string} the conflicting deck name
 * @param constraint {string} the conflicting version range (e.g. "<1.0.0", "*")
 * @return {Manifest} a new manifest with the conflict set
 */
export func addConflict(m as Manifest, name as string, constraint as string) as Manifest {
    def out as Manifest init $m;
    $out.conflicts = depListSet($m.conflicts, deckname.fold($name), $constraint);
    return $out;
}

/**
 * Return a new manifest with a declared conflict removed.
 * @param m {Manifest} the starting manifest
 * @param name {string} the conflicting deck name to remove
 * @return {Manifest} a new manifest without that conflict
 */
export func removeConflict(m as Manifest, name as string) as Manifest {
    def out as Manifest init $m;
    $out.conflicts = depListRemove($m.conflicts, $name);
    return $out;
}

/**
 * Return a new manifest requiring a Jennifer engine version range (added or
 * updated). The engine is "jennifer" or "jennifer-tiny"; the constraint is the
 * range of interpreter versions that can run this deck (e.g. "^0.17.0").
 * @param m {Manifest} the starting manifest
 * @param name {string} the engine name ("jennifer" / "jennifer-tiny")
 * @param constraint {string} the interpreter version range
 * @return {Manifest} a new manifest with the engine requirement set
 */
export func addEngine(m as Manifest, name as string, constraint as string) as Manifest {
    def out as Manifest init $m;
    $out.engines = depListSet($m.engines, $name, $constraint);
    return $out;
}

/**
 * Return a new manifest with an engine requirement removed.
 * @param m {Manifest} the starting manifest
 * @param name {string} the engine name to remove
 * @return {Manifest} a new manifest without that engine requirement
 */
export func removeEngine(m as Manifest, name as string) as Manifest {
    def out as Manifest init $m;
    $out.engines = depListRemove($m.engines, $name);
    return $out;
}

/**
 * Return a new manifest sourcing a deck from a git URL (added or updated). The
 * `[sources]` entry says only *where* the deck's versions come from; the version
 * constraint stays in `[decks]`, so a deck can move between the repository and a
 * git URL without its requirement changing. The deck name is stored folded.
 * @param m {Manifest} the starting manifest
 * @param name {string} the deck name (`@scope/deck`)
 * @param url {string} the git URL to resolve that deck's versions from
 * @return {Manifest} a new manifest with the source set
 */
export func addSource(m as Manifest, name as string, url as string) as Manifest {
    def out as Manifest init $m;
    $out.sources = depListSet($m.sources, deckname.fold($name), $url);
    return $out;
}

/**
 * Return a new manifest mapping a scope pattern to a registry (added or
 * updated).
 *
 * The key is a scope wildcard, a scope name whose deck half is a star, or the
 * bare catch-all star. It is never a deck name: a scope resolves at exactly one
 * registry, and making the deck the unit would reintroduce the ambiguity the
 * mapping exists to remove. The pattern is stored folded, as at parse.
 * @param m {Manifest} the starting manifest
 * @param pattern {string} the scope wildcard, or the catch-all star
 * @param url {string} the registry base URL that scope resolves at
 * @return {Manifest} a new manifest with the mapping set
 */
export func addRegistry(m as Manifest, pattern as string, url as string) as Manifest {
    # The docblock describes the patterns in prose: a slash followed by a star
    # inside a docblock opens a nested block comment.
    def out as Manifest init $m;
    # Folded as at parse, so `@Acme/*` updates the `@acme/*` entry rather than
    # adding a second key that the next parse would refuse.
    $out.registries = depListSet($m.registries, deckname.fold($pattern), $url);
    return $out;
}

/**
 * Return a new manifest with a scope mapping removed, so that scope falls back
 * to the catch-all (or to the CLI's own default when there is none).
 * @param m {Manifest} the starting manifest
 * @param pattern {string} the scope pattern to unmap
 * @return {Manifest} a new manifest without that mapping
 */
export func removeRegistry(m as Manifest, pattern as string) as Manifest {
    def out as Manifest init $m;
    $out.registries = depListRemove($m.registries, deckname.fold($pattern));
    return $out;
}

/**
 * Return a new manifest with a deck's source override removed, so the deck
 * resolves from the repository again.
 * @param m {Manifest} the starting manifest
 * @param name {string} the deck name to un-source
 * @return {Manifest} a new manifest without that source
 */
export func removeSource(m as Manifest, name as string) as Manifest {
    def out as Manifest init $m;
    $out.sources = depListRemove($m.sources, $name);
    return $out;
}

/**
 * Return the git URL a deck is sourced from, or "" when it resolves from the
 * repository.
 * @param m {Manifest} the manifest to inspect
 * @param name {string} the deck name
 * @return {string} the git URL, or "" when there is no source override
 */
export func getSource(m as Manifest, name as string) as string {
    return depListGet($m.sources, $name);
}

/**
 * Return the URL bound to a role in the package's urls map (e.g. "deck",
 * "homepage", "manual"), or "" when that role is absent.
 * @param m {Manifest} the manifest to inspect
 * @param role {string} the URL role
 * @return {string} the URL, or "" if absent
 */
export func getUrl(m as Manifest, role as string) as string {
    if (maps.has($m.pkg.urls, $role)) {
        return $m.pkg.urls[$role];
    }
    return "";
}

/**
 * Return a new manifest with the given URL role set (added or updated).
 * @param m {Manifest} the starting manifest
 * @param role {string} the URL role (e.g. "deck", "homepage", "manual")
 * @param url {string} the URL to bind
 * @return {Manifest} a new manifest with the URL set
 */
export func setUrl(m as Manifest, role as string, url as string) as Manifest {
    def out as Manifest init $m;
    $out.pkg.urls[$role] = $url;
    return $out;
}
