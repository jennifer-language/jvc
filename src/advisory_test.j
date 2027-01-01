# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2027 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.1
#
# White-box tests for advisory.j. Run with:
#
#     jennifer test src/advisory_test.j

use testing;

func body(affected as string) {
    return '{"name":"@acme/tool","advisories":[{"id":"GHSA-a","cve":"CVE-2026-1",' +
        '"severity":"high","summary":"a flaw","url":"https://x.test/a","affected":' + $affected +
        ',"patched":"1.4.2","source":"repository","publishedAt":"1","updatedAt":"1"}]}';
}

# kindOf is the kind of error `parse` throws for a body, "" for none.
func kindOf(text as string) {
    try {
        parse($text, "@acme/tool");
    } catch (err) {
        return $err.kind;
    }
    return "";
}

func testAReplyIsRead() {
    def got as list of Advisory init parse(body('[">=1.0.0, <1.4.2"]'), "@Acme/Tool");
    testing.assertEqual(len($got), 1);
    testing.assertEqual(headline($got[0]), "GHSA-a (CVE-2026-1) [high] a flaw");
    testing.assertEqual($got[0].patched, "1.4.2");
    testing.assertEqual(len(parse('{"name":"@acme/tool","advisories":[]}', "@acme/tool")), 0);
}

# What cannot be read must not pass for "no advisories".
func testAnUnreadableReplyThrows() {
    for (def bad in [
        "",
        "[]",
        '{}',
        '{"name":"@acme/tool"}',
        '{"name":"@acme/other","advisories":[]}',
        '{"name":"@acme/tool","advisories":[{}]}',
        body("[]"),
        body('"*"'),
        body('[""]'),
        body('["<1.0.0,"]'),
        body('["most"]'),
        body("[1]")
    ]) {
        testing.assertEqual($bad + kindOf($bad), $bad + "registry");
    }
}

func testAReplyPastACapThrows() {
    def many as string init strings.replicate('"*",', MAX_RANGES) + '"*"';
    testing.assertEqual(kindOf(body("[" + $many + "]")), "limit");
}

func testAffectsIsAnyRangeAndEveryPart() {
    def a as Advisory init parse(body('[">=1.0.0, <1.4.2","=2.0.0"]'), "@acme/tool")[0];
    for (def v in ["1.0.0", "1.4.1", "1.4.2-rc.1", "2.0.0"]) {
        testing.assertTrue(affects($a, $v));
    }
    for (def v in ["0.9.9", "1.4.2", "2.0.1"]) {
        testing.assertFalse(affects($a, $v));
    }
    testing.assertEqual(len(affecting([$a], "1.0.0")), 1);
    testing.assertEqual(len(affecting([$a], "1.4.2")), 0);
}

func testASummaryCannotForgeALine() {
    def a as Advisory init parse(body('["*"]'), "@acme/tool")[0];
    $a.summary = "a\nchecked 9 deck(s)";
    testing.assertFalse(strings.contains(headline($a), "\n"));
}
