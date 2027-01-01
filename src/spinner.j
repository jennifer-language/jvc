# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2027 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.1

/**
 * One line on stderr that shows a long command is still working. It is drawn
 * by a task of its own, so the caller carries on with the work, and erased
 * before the command prints its report. Nothing is drawn unless stderr is a
 * terminal, and callers need no branch for that.
 *
 * The cursor stays visible: jvc stopped with Ctrl-C could not show it again.
 * @module spinner
 * @example
 * import "./spinner.j" as spinner;
 * def sp as spinner.Spinner init spinner.start("updating");
 * defer spinner.stop($sp);
 * spinner.status($sp, "updating grimoire");
 */

use channel;
use io;
use os;
use strings;
use task;
use term;

/** The animation, one column wide. */
export def const FRAMES as list of string init ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];

# How long one frame stays, in milliseconds.
def const FRAME_MS as int init 80;

# The width assumed when the terminal does not tell its own.
def const FALLBACK_COLS as int init 80;

# Back to the first column, and erase to the end of the line.
def const ERASE as string init "\r\u001b[K";

/**
 * A running spinner.
 * @field texts {channel of string} the texts the task is to show; closing it
 *     stops the task
 * @field worker {task of bool} the drawing task
 */
export def struct Spinner {
    texts as channel of string,
    worker as task of bool
};

/**
 * Start a spinner.
 * @param text {string} the text beside it, one line
 * @return {Spinner} the handle; give it to `stop`, whatever happens in between
 */
export func start(text as string) as Spinner {
    def drawing as bool init os.isTerminal("stderr") and not (os.getEnv("TERM") == "dumb");
    def texts as channel of string init channel.make(1);
    def worker as task of bool init spawn {
        return animate($texts, $text, $drawing);
    };
    return Spinner{texts: $texts, worker: $worker};
}

/**
 * Replace the text beside the spinner.
 * @param sp {Spinner} a running spinner
 * @param text {string} the new text, one line
 */
export func status(sp as Spinner, text as string) as null {
    channel.send($sp.texts, $text);
}

/**
 * Stop a spinner and erase its line. Nothing is written after it returns.
 * @param sp {Spinner} the spinner
 */
export func stop(sp as Spinner) as null {
    channel.close($sp.texts);
    task.wait($sp.worker);
}

# animate draws until the channel is closed, and returns whether it still could
# draw at the end. It keeps reading when it does not draw, or a sender would
# wait for ever.
func animate(texts as channel of string, text as string, drawing as bool) {
    def frame as int init 0;
    while (true) {
        $drawing = $drawing and draw(ERASE + line($frame, $text, columns()));
        try {
            $text = channel.recvTimeout($texts, FRAME_MS);
        } catch (err) {
            if (not ($err.kind == "timeout")) {
                break;
            }
            $frame = $frame + 1;
        }
    }
    return $drawing and draw(ERASE);
}

# draw writes to stderr; false when that failed, so a closed terminal ends the
# animation and not the work.
func draw(text as string) {
    try {
        io.eprintf("%s", $text);
        return true;
    } catch (err) {
        return false;
    }
}

# columns is the terminal's width, read for every frame since it can change.
func columns() {
    try {
        return term.size("stderr").cols;
    } catch (err) {
        return FALLBACK_COLS;
    }
}

/**
 * One frame with its text, cut so that it does not reach the terminal's last
 * column: a line that wraps could not be erased. Pure.
 * @param frame {int} the frame number, from 0
 * @param text {string} the text
 * @param cols {int} the terminal's width
 * @return {string} the line, without control characters for the cursor
 */
export func line(frame as int, text as string, cols as int) as string {
    def out as string init FRAMES[$frame % len(FRAMES)] + " " + strings.replace($text, "\n", " ");
    if (len($out) < $cols) {
        return $out;
    }
    if ($cols < 3) {
        return "";
    }
    return $out[0..$cols - 2] + "…";
}
