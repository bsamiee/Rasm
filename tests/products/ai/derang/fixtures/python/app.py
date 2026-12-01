"""Debuggee of the derang suite: counts past a stated list, with --paced writing its process id and taking one step per line of standard input."""

from collections.abc import Iterator
import itertools
import os
import select
import sys

# --- [CONSTANTS] ------------------------------------------------------------------------

PACED = "--paced"
WAKE = 0.1

# --- [OPERATIONS] -----------------------------------------------------------------------


def lines() -> Iterator[str]:
    """Yield each line of standard input, returning to Python every `WAKE` seconds so code `sys.remote_exec` schedules runs while it waits."""
    while True:
        if not select.select([sys.stdin], [], [], WAKE)[0]:
            continue
        if not (line := sys.stdin.readline()):
            return
        yield line


# --- [COMPOSITION] ----------------------------------------------------------------------


def main() -> None:
    """Write each count past the list, ending at the end of standard input when paced."""
    names = ["ada", "grace", "linus"]
    paced = PACED in sys.argv
    if paced:
        sys.stdout.write(f"{os.getpid()}\n")
        sys.stdout.flush()
    ticks = lines() if paced else itertools.repeat(None)
    for value, _ in enumerate(ticks):
        following = value + len(names)
        sys.stdout.write(f"{following}\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
