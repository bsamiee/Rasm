"""Debuggee of the derang suite: counts past a stated list, with --paced listening through debugpy and taking one step per line of standard input."""

import itertools
import os
import sys

lazy import debugpy

# --- [CONSTANTS] ------------------------------------------------------------------------

PACED = "--paced"

# --- [COMPOSITION] ----------------------------------------------------------------------


def main() -> None:
    """Write each count past the list, ending at the end of standard input when paced."""
    names = ["ada", "grace", "linus"]
    paced = PACED in sys.argv
    if paced:
        _, port = debugpy.listen(("127.0.0.1", 0))
        sys.stdout.write(f"{port}\n{os.getpid()}\n")
        sys.stdout.flush()
    ticks = iter(sys.stdin.readline, "") if paced else itertools.repeat(None)
    for value, _ in enumerate(ticks):
        following = value + len(names)
        sys.stdout.write(f"{following}\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
