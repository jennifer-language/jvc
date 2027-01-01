# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2027 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.1
#
# White-box tests for spinner.j. Run with:
#
#     jennifer test src/spinner_test.j

use testing;

func testALineStaysInsideTheTerminal() {
    testing.assertEqual(line(0, "updating", 80), "⠋ updating");
    testing.assertEqual(line(10, "updating", 80), "⠋ updating");
    testing.assertEqual(line(1, "a\nb", 80), "⠙ a b");
    testing.assertEqual(line(0, "updating", 11), "⠋ updating");
    testing.assertEqual(line(0, "updating", 10), "⠋ updati…");
    for (def cols in 0..12) {
        testing.assertTrue(len(line(0, "updating", $cols)) < $cols or $cols == 0);
    }
}

# Off a terminal it draws nothing, and still takes any number of texts.
func testItRunsWithoutDrawing() {
    def texts as channel of string init channel.make(1);
    def worker as task of bool init spawn {
        return animate($texts, "start", false);
    };
    def sp as Spinner init Spinner{texts: $texts, worker: $worker};
    for (def i in 0..50) {
        status($sp, "text");
    }
    channel.close($texts);
    testing.assertFalse(task.wait($worker));
}

func testNothingIsShownAfterStop() {
    def sp as Spinner init start("working");
    status($sp, "still working");
    stop($sp);
    def kind as string init "";
    try {
        status($sp, "late");
    } catch (err) {
        $kind = $err.kind;
    }
    testing.assertEqual($kind, "closed");
}
