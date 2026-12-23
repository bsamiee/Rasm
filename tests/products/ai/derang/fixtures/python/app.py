"""Debuggee of the derang suite: counts past a stated list, with --paced writing its process id and taking one step per line of standard input."""

import itertools
import os
import select
import sys

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def main() -> None:
    """Write each count past the list, ending at the end of standard input when paced, and wake every 0.1 s while waiting so code `sys.remote_exec` schedules runs."""
    names = ["ada", "grace", "linus"]
    paced = "--paced" in sys.argv
    with open(sys.stdin.fileno(), "rb", buffering=0, closefd=False) as received, open(sys.stdout.fileno(), "w", encoding="utf-8", buffering=1, closefd=False) as written:

        def ready() -> bytes | None:
            return received.readline() if select.select([received], [], [], 0.1)[0] else None

        def counted(value: int) -> str:
            following = value + len(names)
            return f"{following}\n"

        ticks = filter(None, iter(ready, b"")) if paced else itertools.repeat(None)
        written.writelines(itertools.chain([f"{os.getpid()}\n"] if paced else [], (counted(value) for value, _ in enumerate(ticks))))


if __name__ == "__main__":
    main()
