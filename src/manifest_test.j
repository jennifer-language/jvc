# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
#
# White-box tests for manifest.j. Run with:
#
#     jennifer test src/manifest_test.j

use testing;
use os;

func tmpPath(name as string) {
    return scratchRoot() + "/jvc_manifest_" + $name;
}

func testDetectFormat() {
    testing.assertEqual(detectFormat("deck.toml"), "toml");
    testing.assertEqual(detectFormat("a/b/deck.json"), "json");
    testing.assertEqual(detectFormat("deck.yaml"), "yaml");
    testing.assertEqual(detectFormat("deck.yml"), "yaml");
}

func testDetectFormatRejectsUnknown() {
    testing.assertThrows("detectBad", "manifest");
}

func detectBad() {
    detectFormat("deck.ini");
}

func testParseTomlFullSchema() {
    def src as string init "[package]\n" +
        "name = \"demo\"\n" +
        "version = \"0.3.0\"\n" +
        "description = \"a demo deck\"\n" +
        "license = \"LGPL-3.0-only\"\n" +
        "authors = [\"edv@gmi.eu\", \"ada\"]\n" +
        "keywords = [\"cli\", \"demo\"]\n" +
        "[package.urls]\n" +
        "deck = \"https://reg.test/demo\"\n" +
        "homepage = \"https://example.test/demo\"\n" +
        "manual = \"https://example.test/demo/docs\"\n" +
        "[engines]\n" +
        "jennifer = \"^0.17.0\"\n" +
        "[decks]\n" +
        "ansi = \"^1.2.0\"\n" +
        "csv = \"~0.4.0\"\n" +
        "[dev-decks]\n" +
        "prometheus = \"^1.0.0\"\n" +
        "[conflicts]\n" +
        "oldjvc = \"<1.0.0\"\n";
    def m as Manifest init parse($src, "toml");
    testing.assertEqual($m.pkg.name, "demo");
    testing.assertEqual($m.pkg.version, "0.3.0");
    testing.assertEqual($m.pkg.description, "a demo deck");
    testing.assertEqual($m.pkg.license, "LGPL-3.0-only");
    testing.assertEqual(getUrl($m, "deck"), "https://reg.test/demo");
    testing.assertEqual(getUrl($m, "homepage"), "https://example.test/demo");
    testing.assertEqual(getUrl($m, "manual"), "https://example.test/demo/docs");
    testing.assertEqual(len($m.pkg.authors), 2);
    testing.assertEqual($m.pkg.authors[0], "edv@gmi.eu");
    testing.assertEqual(len($m.pkg.keywords), 2);
    testing.assertEqual(len($m.decks), 2);
    testing.assertEqual($m.decks[0].name, "ansi");
    testing.assertEqual($m.decks[0].constraint, "^1.2.0");
    testing.assertEqual(len($m.devDecks), 1);
    testing.assertEqual($m.devDecks[0].name, "prometheus");
    testing.assertEqual(depListGet($m.engines, "jennifer"), "^0.17.0");
    testing.assertEqual(depListGet($m.conflicts, "oldjvc"), "<1.0.0");
}

# topLevelDoc is a manifest in format with a valid [package] and field also at
# its top level, written as the field's type wants it.
func topLevelDoc(format as string, field as string) {
    def value as string init '"x"';
    if (lists.contains(["authors", "keywords", "capabilities"], $field)) {
        $value = '["x"]';
    }
    if ($format == "toml") {
        if ($field == "urls") {
            $value = '{deck = "x"}';
        }
        return $field + " = " + $value +
            "\n[package]\nname = \"@acme/x\"\nversion = \"1.0.0\"\n";
    }
    if ($field == "urls") {
        $value = '{"deck": "x"}';
    }
    if ($format == "yaml") {
        return $field + ": " + $value + "\npackage:\n  name: \"@acme/x\"\n  version: \"1.0.0\"\n";
    }
    return '{"' + $field + '": ' + $value + ', "package": {"name": "@acme/x", "version": "1.0.0"}}';
}

# The registry reads [package] only and refuses a manifest with one of its
# fields at the top level, so jvc refuses it too rather than reading another
# deck than the registry would record: every field, in every encoding.
func testAPackageFieldAtTheTopLevelIsRefused() {
    for (def format in ["toml", "yaml", "json"]) {
        for (def field in [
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
        ]) {
            def kind as string init "";
            def msg as string init "";
            try {
                parse(topLevelDoc($format, $field), $format);
            } catch (e) {
                $kind = $e.kind;
                $msg = $e.message;
            }
            testing.assertEqual(
                $format + " " + $field + ": " + $kind,
                $format + " " + $field + ": manifest");
            testing.assertContains($msg, "`" + $field + "` is at the top level");
            testing.assertContains($msg, "belong in [package]");
        }
    }
}

# Without [package] the top-level name is refused too, not read as no name.
func testATopLevelNameWithoutAPackageTableIsRefused() {
    def kind as string init "";
    try {
        parse("name = \"loose\"\nversion = \"1.0.0\"\n[decks]\nansi = \"*\"\n", "toml");
    } catch (e) {
        $kind = $e.kind;
    }
    testing.assertEqual($kind, "manifest");
}

# The tables that do belong at the top level, and [package.urls], still read.
func testTheTopLevelTablesStillRead() {
    def m as Manifest init parse(
        '{"package": {"name": "@acme/x", "version": "1.0.0", ' +
            '"urls": {"deck": "u"}, "bin": "b"}, "engines": {"jennifer": ">=0.28.0"}, ' +
            '"registries": {"@acme": "https://r.example"}}',
        "json");
    testing.assertEqual($m.pkg.urls["deck"], "u");
    testing.assertEqual($m.pkg.bin, "b");
    testing.assertEqual(len($m.engines), 1);
    testing.assertEqual(len($m.registries), 1);
}

func testParseJson() {
    def src as string init '{"package":{"name":"demo","version":"0.3.0"},' +
        '"decks":{"ansi":"^1.2.0"}}';
    def m as Manifest init parse($src, "json");
    testing.assertEqual($m.pkg.name, "demo");
    testing.assertEqual($m.pkg.description, "");
    testing.assertEqual(len($m.decks), 1);
    testing.assertEqual($m.decks[0].constraint, "^1.2.0");
}

# --- [sources] (per-deck git source overrides) ------------------------------

# a source override must survive all three encodings, since a git-sourced deck
# is otherwise indistinguishable from a repository one in the manifest
func testSourcesRoundTripInEveryFormat() {
    def m as Manifest init empty("mydeck", "1.0.0");
    $m = addDependency($m, "@acme/routeros", "^1.0.0");
    $m = addSource($m, "@acme/routeros", "https://github.com/acme/deck-routeros.git");
    for (def format in ["toml", "yaml", "json"]) {
        def back as Manifest init parse(encode($m, $format), $format);
        testing.assertEqual(
            getSource($back, "@acme/routeros"),
            "https://github.com/acme/deck-routeros.git");
        # the constraint stays in [decks], independent of the source
        testing.assertEqual(getConstraint($back, "@acme/routeros"), "^1.0.0");
    }
}

func testGetSourceOfAnUnsourcedDeck() {
    def m as Manifest init empty("mydeck", "1.0.0");
    $m = addDependency($m, "@acme/routeros", "^1.0.0");
    testing.assertEqual(getSource($m, "@acme/routeros"), "");
}

func testRemoveSourceLeavesTheRequirement() {
    def m as Manifest init empty("mydeck", "1.0.0");
    $m = addDependency($m, "@acme/routeros", "^1.0.0");
    $m = addSource($m, "@acme/routeros", "https://x/r.git");
    $m = removeSource($m, "@acme/routeros");
    testing.assertEqual(getSource($m, "@acme/routeros"), "");
    testing.assertTrue(hasDependency($m, "@acme/routeros"));
}

func testAddSourceReplacesAnExistingUrl() {
    def m as Manifest init empty("mydeck", "1.0.0");
    $m = addSource($m, "@acme/routeros", "https://old/r.git");
    $m = addSource($m, "@acme/routeros", "https://new/r.git");
    testing.assertEqual(len($m.sources), 1);
    testing.assertEqual(getSource($m, "@acme/routeros"), "https://new/r.git");
}

# a manifest written before [sources] existed still parses
func testManifestWithoutSourcesParses() {
    def m as Manifest init parse("[package]\nname = \"x\"\nversion = \"1.0.0\"\n", "toml");
    testing.assertEqual(len($m.sources), 0);
}

func testTomlRoundTrip() {
    def m as Manifest init empty("mydeck", "1.0.0");
    $m.pkg.description = "round trip";
    $m.pkg.license = "MIT";
    $m.pkg.authors = ["edv@gmi.eu"];
    $m = setUrl($m, "deck", "https://reg.test/mydeck");
    $m = setUrl($m, "homepage", "https://mydeck.test");
    $m = addEngine($m, "jennifer", "^0.17.0");
    $m = addDependency($m, "ansi", "^1.2.0");
    $m = addDependency($m, "semver", ">=1.0.0");
    $m = addDevDependency($m, "prometheus", "^1.0.0");
    $m = addConflict($m, "oldjvc", "<1.0.0");
    def text as string init encode($m, "toml");
    def back as Manifest init parse($text, "toml");
    testing.assertEqual($back.pkg.name, "mydeck");
    testing.assertEqual($back.pkg.description, "round trip");
    testing.assertEqual($back.pkg.license, "MIT");
    testing.assertEqual(getUrl($back, "deck"), "https://reg.test/mydeck");
    testing.assertEqual(getUrl($back, "homepage"), "https://mydeck.test");
    testing.assertEqual(len($back.pkg.authors), 1);
    testing.assertEqual(len($back.decks), 2);
    testing.assertEqual(getConstraint($back, "ansi"), "^1.2.0");
    testing.assertEqual(depListGet($back.devDecks, "prometheus"), "^1.0.0");
    testing.assertEqual(depListGet($back.engines, "jennifer"), "^0.17.0");
    testing.assertEqual(depListGet($back.conflicts, "oldjvc"), "<1.0.0");
}

func testJsonRoundTrip() {
    def m as Manifest init empty("mydeck", "1.0.0");
    $m = setUrl($m, "deck", "https://reg.test/mydeck");
    $m = addDependency($m, "csv", "~0.4.0");
    $m = addConflict($m, "legacy", "*");
    def text as string init encode($m, "json");
    def back as Manifest init parse($text, "json");
    testing.assertEqual(getUrl($back, "deck"), "https://reg.test/mydeck");
    testing.assertEqual(getConstraint($back, "csv"), "~0.4.0");
    testing.assertEqual(depListGet($back.conflicts, "legacy"), "*");
}

func testGetUrlAbsent() {
    def m as Manifest init empty("d", "1.0.0");
    testing.assertEqual(getUrl($m, "deck"), "");
    $m = setUrl($m, "deck", "u");
    testing.assertEqual(getUrl($m, "deck"), "u");
}

func testAddReplacesExistingConstraint() {
    def m as Manifest init empty("d", "1.0.0");
    $m = addDependency($m, "ansi", "^1.0.0");
    $m = addDependency($m, "ansi", "^2.0.0");
    testing.assertEqual(len($m.decks), 1);
    testing.assertEqual(getConstraint($m, "ansi"), "^2.0.0");
}

func testAddIsImmutable() {
    def m as Manifest init empty("d", "1.0.0");
    def grown as Manifest init addDependency($m, "ansi", "^1.0.0");
    testing.assertFalse(hasDependency($m, "ansi"));
    testing.assertTrue(hasDependency($grown, "ansi"));
}

func testDevAndRuntimeAreSeparate() {
    def m as Manifest init empty("d", "1.0.0");
    $m = addDependency($m, "ansi", "^1.0.0");
    $m = addDevDependency($m, "ansi", "^1.0.0");
    $m = removeDependency($m, "ansi");
    testing.assertFalse(hasDependency($m, "ansi"));
    testing.assertTrue(depListHas($m.devDecks, "ansi"));
}

func testGetConstraintAbsent() {
    def m as Manifest init empty("d", "1.0.0");
    testing.assertEqual(getConstraint($m, "nope"), "");
}

func testSaveLoadRoundTrip() {
    def path as string init tmpPath("save.toml");
    def m as Manifest init empty("saved", "2.1.0");
    $m = addDependency($m, "ansi", "^1.2.0");
    save($m, $path);
    def back as Manifest init load($path);
    testing.assertEqual($back.pkg.name, "saved");
    testing.assertEqual($back.pkg.version, "2.1.0");
    testing.assertEqual(getConstraint($back, "ansi"), "^1.2.0");
    fs.remove($path);
}

func testFindManifestPrefersToml() {
    def dir as string init scratchRoot() + "/jvc_find_test";
    fs.mkdirAll($dir);
    def tomlPath as string init $dir + "/deck.toml";
    fs.writeString($tomlPath, "name = \"x\"\nversion = \"0.1.0\"\n");
    testing.assertEqual(findManifest($dir), $tomlPath);
    fs.remove($tomlPath);
    testing.assertEqual(findManifest($dir), "");
    fs.removeAll($dir);
}

func findBoth() {
    findManifest(scratchRoot() + "/jvc_find_both");
}

func testFindManifestRejectsBoth() {
    def dir as string init scratchRoot() + "/jvc_find_both";
    fs.mkdirAll($dir);
    fs.writeString($dir + "/deck.toml", "name = \"x\"\n");
    fs.writeString($dir + "/deck.json", '{"name":"x"}');
    testing.assertThrows("findBoth", "manifest");
    fs.removeAll($dir);
}

# A scoped dependency key (@scope/deck) contains a "/", which must round-trip
# through the toml/json pointer layer as a single key.
func testScopedDependencyRoundTripToml() {
    def m as Manifest init empty("myapp", "0.1.0");
    $m = addDependency($m, "@jennifer/routeros", "^0.1.0");
    def text as string init encode($m, "toml");
    testing.assertContains($text, "\"@jennifer/routeros\" = \"^0.1.0\"");
    def back as Manifest init parse($text, "toml");
    testing.assertEqual(getConstraint($back, "@jennifer/routeros"), "^0.1.0");
}

func testScopedDependencyRoundTripJson() {
    def m as Manifest init empty("myapp", "0.1.0");
    $m = addDependency($m, "@jennifer/routeros", "^0.1.0");
    def back as Manifest init parse(encode($m, "json"), "json");
    testing.assertEqual(getConstraint($back, "@jennifer/routeros"), "^0.1.0");
}

# --- YAML manifests ---------------------------------------------------------

func testParseYamlFullSchema() {
    def src as string init "package:\n" +
        "  name: demo\n" +
        "  version: \"0.3.0\"\n" +
        "  urls:\n" +
        "    deck: https://reg.test/demo\n" +
        "engines:\n" +
        "  jennifer: \"^0.17.0\"\n" +
        "decks:\n" +
        "  ansi: \"^1.2.0\"\n";
    def m as Manifest init parse($src, "yaml");
    testing.assertEqual($m.pkg.name, "demo");
    testing.assertEqual($m.pkg.version, "0.3.0");
    testing.assertEqual(getUrl($m, "deck"), "https://reg.test/demo");
    testing.assertEqual(getConstraint($m, "ansi"), "^1.2.0");
    testing.assertEqual(depListGet($m.engines, "jennifer"), "^0.17.0");
}

func testYamlRoundTrip() {
    def m as Manifest init empty("ydeck", "1.0.0");
    $m = setUrl($m, "deck", "https://reg.test/ydeck");
    $m = addDependency($m, "ansi", "^1.2.0");
    $m = addDependency($m, "@jennifer/net", "*");
    def back as Manifest init parse(encode($m, "yaml"), "yaml");
    testing.assertEqual($back.pkg.name, "ydeck");
    testing.assertEqual(getUrl($back, "deck"), "https://reg.test/ydeck");
    testing.assertEqual(getConstraint($back, "ansi"), "^1.2.0");
    # scoped key with "/" and a "*" wildcard both survive the YAML round-trip
    testing.assertEqual(getConstraint($back, "@jennifer/net"), "*");
}

func testFindManifestYaml() {
    def dir as string init scratchRoot() + "/jvc_find_yaml";
    fs.removeAll($dir);
    fs.mkdirAll($dir);
    def p as string init $dir + "/deck.yaml";
    fs.writeString($p, "package:\n  name: y\n  version: \"0.1.0\"\n");
    testing.assertEqual(findManifest($dir), $p);
    testing.assertEqual(detectFormat(findManifest($dir)), "yaml");
    fs.removeAll($dir);
}

func testFindManifestYml() {
    def dir as string init scratchRoot() + "/jvc_find_yml";
    fs.removeAll($dir);
    fs.mkdirAll($dir);
    fs.writeString($dir + "/deck.yml", "package:\n  name: y\n");
    testing.assertEqual(findManifest($dir), $dir + "/deck.yml");
    fs.removeAll($dir);
}

func findTomlYaml() {
    findManifest(scratchRoot() + "/jvc_find_ty");
}

func testFindManifestRejectsTomlPlusYaml() {
    def dir as string init scratchRoot() + "/jvc_find_ty";
    fs.removeAll($dir);
    fs.mkdirAll($dir);
    fs.writeString($dir + "/deck.toml", "name = \"x\"\n");
    fs.writeString($dir + "/deck.yaml", "package:\n  name: x\n");
    testing.assertThrows("findTomlYaml", "manifest");
    fs.removeAll($dir);
}

# --- url roles are pointer-escaped -------------------------------------------

func testUrlRolesWithSlashOrTildeRoundTripInEveryFormat() {
    # toml and json addressed the role unescaped: "docs/api" threw and
    # "a~1b" read the "a/b" entry
    def m as Manifest init empty("mydeck", "1.0.0");
    $m = setUrl($m, "docs/api", "https://example.test/api");
    $m = setUrl($m, "a~1b", "https://example.test/tilde");
    $m = setUrl($m, "a/b", "https://example.test/slash");
    for (def format in ["toml", "yaml", "json"]) {
        def back as Manifest init parse(encode($m, $format), $format);
        testing.assertEqual(getUrl($back, "docs/api"), "https://example.test/api");
        testing.assertEqual(getUrl($back, "a~1b"), "https://example.test/tilde");
        testing.assertEqual(getUrl($back, "a/b"), "https://example.test/slash");
    }
}

func testAHandWrittenUrlRoleWithASlashParses() {
    def toml as string init "[package]\nname = \"x\"\n[package.urls]\n" +
        "\"docs/api\" = \"https://x\"\n";
    testing.assertEqual(getUrl(parse($toml, "toml"), "docs/api"), "https://x");
    def json as string init '{"package":{"name":"x","urls":{"docs/api":"https://x"}}}';
    testing.assertEqual(getUrl(parse($json, "json"), "docs/api"), "https://x");
}

# --- deck names are folded ---------------------------------------------------

func testDeckKeysAreFoldedInEveryFormat() {
    def texts as map of string to string init {
        "toml": "[decks]\n\"@Acme/App\" = \"^1.0.0\"\n[dev-decks]\n\"@Acme/Dev\" = \"*\"\n" +
            "[conflicts]\n\"@Acme/Old\" = \"<1.0.0\"\n" +
            "[sources]\n\"@Acme/App\" = \"https://x/a.git\"\n" +
            "[engines]\njennifer = \"*\"\n",
        "yaml": "decks:\n  \"@Acme/App\": \"^1.0.0\"\ndev-decks:\n  \"@Acme/Dev\": \"*\"\n" +
            "conflicts:\n  \"@Acme/Old\": \"<1.0.0\"\n" +
            "sources:\n  \"@Acme/App\": \"https://x/a.git\"\n" +
            "engines:\n  jennifer: \"*\"\n",
        "json": '{"decks":{"@Acme/App":"^1.0.0"},"dev-decks":{"@Acme/Dev":"*"},' +
            '"conflicts":{"@Acme/Old":"<1.0.0"},"sources":{"@Acme/App":"https://x/a.git"},' +
            '"engines":{"jennifer":"*"}}'
    };
    for (def format in $texts) {
        def m as Manifest init parse($texts[$format], $format);
        testing.assertEqual($m.decks[0].name, "@acme/app");
        testing.assertEqual($m.devDecks[0].name, "@acme/dev");
        testing.assertEqual($m.conflicts[0].name, "@acme/old");
        testing.assertEqual($m.sources[0].name, "@acme/app");
        testing.assertEqual($m.engines[0].name, "jennifer");
    }
}

func testTwoKeysFoldingToOneDeckAreRefused() {
    testing.assertThrows("parseFoldClashToml", "manifest");
    testing.assertThrows("parseFoldClashYaml", "manifest");
    testing.assertThrows("parseFoldClashJson", "manifest");
}

func parseFoldClashToml() {
    parse("[decks]\n\"@acme/app\" = \"^1.0.0\"\n\"@Acme/App\" = \"^2.0.0\"\n", "toml");
}

func parseFoldClashYaml() {
    parse("sources:\n  \"@acme/app\": a\n  \"@ACME/app\": b\n", "yaml");
}

func parseFoldClashJson() {
    parse('{"conflicts":{"@acme/app":"*","@Acme/app":"*"}}', "json");
}

func testTheFoldClashNamesBothKeys() {
    def msg as string init "";
    try {
        parseFoldClashToml();
    } catch (e) {
        $msg = $e.message;
    }
    testing.assertContains($msg, "[decks]");
    testing.assertContains($msg, "@acme/app");
    testing.assertContains($msg, "@Acme/App");
}

func testTheDeckEditorsMatchAndStoreFolded() {
    def m as Manifest init parse("[decks]\n\"@Acme/App\" = \"^1.0.0\"\n", "toml");
    $m = addDependency($m, "@ACME/app", "^2.0.0");
    testing.assertEqual(len($m.decks), 1);
    testing.assertEqual($m.decks[0].name, "@acme/app");
    testing.assertEqual(getConstraint($m, "@Acme/APP"), "^2.0.0");
    testing.assertTrue(hasDependency($m, "@acme/APP"));
    $m = addSource($m, "@Acme/App", "https://x/a.git");
    testing.assertEqual($m.sources[0].name, "@acme/app");
    testing.assertEqual(getSource($m, "@acme/app"), "https://x/a.git");
    $m = removeDependency($m, "@Acme/App");
    testing.assertEqual(len($m.decks), 0);
    # a hand-written scope pattern is replaced in place, not duplicated
    def regs as list of Dependency init depListSet([], "@Acme/*", "https://a");
    $regs = depListSet($regs, "@acme/*", "https://b");
    testing.assertEqual(len($regs), 1);
    testing.assertEqual(depListGet($regs, "@ACME/*"), "https://b");
}

# --- registries keys fold like the names they match --------------------------

# A scope pattern matches folded deck names, so a hand-written "@Acme/*" comes
# back as "@acme/*" from every format; the catch-all is unchanged.
func testRegistryKeysAreFoldedInEveryFormat() {
    def texts as map of string to string init {
        "toml": "[registries]\n\"@Acme/*\" = \"https://a\"\n\"*\" = \"https://b\"\n",
        "yaml": "registries:\n  \"@Acme/*\": \"https://a\"\n  \"*\": \"https://b\"\n",
        "json": '{"registries":{"@Acme/*":"https://a","*":"https://b"}}'
    };
    for (def format in $texts) {
        def m as Manifest init parse($texts[$format], $format);
        testing.assertEqual($m.registries[0].name, "@acme/*");
        testing.assertEqual($m.registries[1].name, "*");
    }
}

# Two spellings of one scope are refused, not parsed with the first silently winning.
func testTwoRegistryKeysFoldingToOneScopeAreRefused() {
    testing.assertThrows("parseRegistryClashToml", "manifest");
    testing.assertThrows("parseRegistryClashYaml", "manifest");
    testing.assertThrows("parseRegistryClashJson", "manifest");
}

func parseRegistryClashToml() {
    parse("[registries]\n\"@Acme/*\" = \"https://a\"\n\"@acme/*\" = \"https://b\"\n", "toml");
}

func parseRegistryClashYaml() {
    parse("registries:\n  \"@acme/*\": a\n  \"@ACME/*\": b\n", "yaml");
}

func parseRegistryClashJson() {
    parse('{"registries":{"@acme/*":"a","@Acme/*":"b"}}', "json");
}

func testTheRegistryClashNamesBothKeys() {
    def msg as string init "";
    try {
        parseRegistryClashToml();
    } catch (e) {
        $msg = $e.message;
    }
    testing.assertContains($msg, "[registries]");
    testing.assertContains($msg, "@Acme/*");
    testing.assertContains($msg, "@acme/*");
    testing.assertContains($msg, "scope pattern");
}

func testTheRegistryEditorsStoreFolded() {
    def m as Manifest init addRegistry(empty("x", "0.1.0"), "@Acme/*", "https://a");
    testing.assertEqual($m.registries[0].name, "@acme/*");
    $m = addRegistry($m, "@ACME/*", "https://b");
    testing.assertEqual(len($m.registries), 1);
    testing.assertEqual($m.registries[0].constraint, "https://b");
    $m = removeRegistry($m, "@Acme/*");
    testing.assertEqual(len($m.registries), 0);
}

# --- a field of the wrong type is a manifest error naming the field ---------

# wrongType parses a source and returns the error, or fails when none is raised.
func wrongType(text as string, format as string) {
    try {
        parse($text, $format);
    } catch (e) {
        return $e;
    }
    throw Error{
        kind: "assertion",
        message: "parsed without an error: " + $text,
        file: "",
        line: 0,
        col: 0
    };
}

func testAFieldOfTheWrongTypeIsAManifestError() {
    def cases as list of list of string init [
        ["toml", "[package]\nversion = 1.0\n", "version"],
        ["toml", "[package]\nauthors = \"me\"\n", "authors"],
        ["toml", "decks = \"x\"\n", "[decks]"],
        ["toml", '[decks]
ansi = { version = "1" }
', "ansi"],
        ["toml", "[package]\nkeywords = [1]\n", "keywords"],
        ["toml", "[package.urls]\ndeck = 3\n", "deck"],
        ["yaml", "package:\n  version: 1.10\n", "version"],
        ["yaml", "decks:\n  ansi: 1\n", "ansi"],
        ["yaml", "engines: [a]\n", "[engines]"],
        ["json", '{"package":{"name":7}}', "name"],
        ["json", '{"registries":{"*":null}}', "*"],
        ["toml", "[package\n", "TOML"],
        ["json", '{', "JSON"]
    ];
    for (def c in $cases) {
        def e as Error init wrongType($c[1], $c[0]);
        testing.assertEqual($e.kind, "manifest");
        testing.assertContains($e.message, $c[2]);
    }
}

func testAnUnquotedVersionSaysToQuoteIt() {
    def e as Error init wrongType("[package]\nversion = 1.0\n", "toml");
    testing.assertContains($e.message, "[package] version");
    testing.assertContains($e.message, "quote it");
}

# `[engines]` keys keep their spelling at parse (only the deck tables fold), but
# are looked up case-insensitively, so two spellings of one engine are refused
# like a deck table's.
func testTwoSpellingsOfOneEngineAreRefused() {
    testing.assertThrows("parseEngineClash", "manifest");
    def m as Manifest init parse("[engines]\nJennifer = \">=0.25.0\"\n", "toml");
    testing.assertEqual($m.engines[0].name, "Jennifer");
}

func parseEngineClash() {
    parse("[engines]\njennifer = \">=0.25.0\"\nJennifer = \"*\"\n", "toml");
}

# A YAML scalar or a JSON array is valid syntax but no manifest; read as one it
# came out empty, and a git tag holding it was reported as declaring "".
func testADocumentThatIsNotATableIsRefused() {
    testing.assertThrows("parseYamlScalar", "manifest");
    testing.assertThrows("parseJsonArray", "manifest");
    def msg as string init "";
    try {
        parseJsonArray();
    } catch (e) {
        $msg = $e.message;
    }
    testing.assertContains($msg, "the manifest: expected a table, found an array");
}

func parseYamlScalar() {
    parse("hello", "yaml");
}

func parseJsonArray() {
    parse("[1]", "json");
}

func testAnEmptyYamlDocumentIsAnEmptyManifest() {
    testing.assertEqual(parse("", "yaml").pkg.name, "");
}

# --- where a manifest error points ------------------------------------------

# loadError loads a manifest written with the given text and returns the
# manifest error's message ("" when it loads).
func loadError(name as string, text as string) {
    def p as string init tmpPath($name);
    fs.writeString($p, $text);
    defer fs.remove($p);
    try {
        load($p);
    } catch (err) {
        return $err.message;
    }
    return "";
}

# A [package] field written below the [package.urls] header is in that table,
# as TOML reads it; the error names the real table, the file, and the fix.
func testAPackageFieldBelowTheUrlsHeaderSaysToMoveIt() {
    def text as string init strings.join(
        [
            "[package]",
            'name = "@acme/x"',
            "[package.urls]",
            'deck = "https://example.org/deck.toml"',
            "capabilities = []",
            ""
        ],
        "\n");
    def msg as string init loadError("stray.toml", $text);
    testing.assertTrue(strings.startsWith($msg, tmpPath("stray.toml") + ": "));
    testing.assertContains($msg, "[package.urls] capabilities: expected a string, found an array");
    testing.assertContains($msg, "move it above the [package.urls] line");
}

# The same trap under a dependency table.
func testAPackageFieldBelowTheEnginesHeaderSaysToMoveIt() {
    def text as string init "[engines]\njennifer = \">=0.25.0\"\nkeywords = [\"a\"]\n";
    def msg as string init loadError("strayengines.toml", $text);
    testing.assertContains($msg, "[engines] keywords: expected a string");
    testing.assertContains($msg, "move it above the [engines] line");
}

# Any other non-string entry keeps the plain message.
func testAnotherWrongEntryGetsNoMoveAdvice() {
    def msg as string init loadError("badurl.toml", "[package.urls]\nhome = [1]\n");
    testing.assertContains($msg, "[package.urls] home: expected a string, found an array");
    testing.assertFalse(strings.contains($msg, "move it"));
}

# --- the mapping alone --------------------------------------------------------

# A command that needs only the scope mapping reads it past a fault elsewhere.
func testTheRegistriesAreReadPastAFaultElsewhere() {
    def p as string init tmpPath("regs.toml");
    fs.writeString(
        $p,
        strings.join(
            [
                "[package.urls]",
                "capabilities = []",
                "[registries]",
                '"@acme/*" = "https://r.example"',
                ""
            ],
            "\n"));
    def regs as list of Dependency init loadRegistries($p);
    fs.remove($p);
    testing.assertEqual(len($regs), 1);
    testing.assertEqual($regs[0].name, "@acme/*");
    testing.assertEqual($regs[0].constraint, "https://r.example");
}

# A bad mapping, or a document that does not decode, is never guessed past.
func testABadMappingOrDocumentStillFails() {
    def msg as string init regsError("regsbad.toml", "[registries]\n\"@acme/*\" = 5\n");
    testing.assertContains($msg, "regsbad.toml: [registries] @acme/*: expected a string");
    testing.assertContains(regsError("regsjunk.toml", "[registries\n"), "not valid TOML");
    testing.assertContains(regsError("regs.json", "[1]"), "regs.json: ");
}

# regsError is loadRegistries' manifest error for a file with the given text.
func regsError(name as string, text as string) {
    def p as string init tmpPath($name);
    fs.writeString($p, $text);
    defer fs.remove($p);
    try {
        loadRegistries($p);
    } catch (err) {
        return $err.message;
    }
    return "";
}

# scratchRoot is this suite's temp directory, created on demand. tearDown
# removes it after every test, passed or failed, so no run leaves a fixture
# behind in the shared temp directory.
func scratchRoot() {
    def dir as string init os.tempDir() + "/jvc_test_manifest";
    fs.mkdirAll($dir);
    return $dir;
}

func tearDown() {
    fs.removeAll(os.tempDir() + "/jvc_test_manifest");
}

# kindOfParse is the kind of error parsing text in a format throws, "" for none.
func kindOfParse(text as string, format as string) {
    try {
        parse($text, $format);
    } catch (err) {
        return $err.kind;
    }
    return "";
}

# A manifest arrives from git tags and archives, so it is decoded under tight
# caps, and a reached cap keeps its kind rather than becoming "manifest".
func testADeepManifestIsALimitInEveryFormat() {
    def json as string init "";
    def yaml as string init "";
    def toml as string init "x = ";
    for (def i in 0..2000) {
        $json = $json + "[";
        $yaml = $yaml + "[";
        $toml = $toml + "[";
    }
    testing.assertEqual(kindOfParse($json, "json"), "limit");
    testing.assertEqual(kindOfParse($yaml, "yaml"), "limit");
    testing.assertEqual(kindOfParse($toml, "toml"), "limit");
    # past the manifest cap, far below the decoders' own
    def nested as string init "";
    for (def i in 0..MAX_DEPTH + 1) {
        $nested = $nested + "[";
    }
    testing.assertEqual(kindOfParse($nested, "json"), "limit");
    # a syntax error is still the manifest's own kind
    testing.assertEqual(kindOfParse('{', "json"), "manifest");
    testing.assertEqual(kindOfParse("[package", "toml"), "manifest");
}
