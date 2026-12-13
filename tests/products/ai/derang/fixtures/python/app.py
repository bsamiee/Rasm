"""Debuggee of the derang suite: counts past a stated list, with --paced writing its process id and taking one step per line of standard input."""

from collections import deque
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
    with open(sys.stdin.fileno(), encoding="utf-8", closefd=False) as standard:

        def ready_line() -> str | None:
            return standard.readline() if select.select([standard], [], [], WAKE)[0] else None

        yield from filter(None, iter(ready_line, ""))


# --- [COMPOSITION] ----------------------------------------------------------------------


def main() -> None:
    """Write each count past the list, ending at the end of standard input when paced."""
    names = ["ada", "grace", "linus"]
    paced = PACED in sys.argv

    def emit(value: int) -> None:
        sys.stdout.write(f"{value}\n")
        sys.stdout.flush()

    def counted(value: int) -> None:
        following = value + len(names)
        emit(following)

    match paced:
        case True:
            emit(os.getpid())
        case False:
            pass
    ticks = lines() if paced else itertools.repeat(None)
    deque((counted(value) for value, _ in enumerate(ticks)), maxlen=0)


if __name__ == "__main__":
    main()
