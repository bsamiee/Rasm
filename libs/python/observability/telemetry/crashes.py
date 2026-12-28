"""Tracebacks of a process that dies in native code, in a file of its own."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
import faulthandler
from functools import partial
from heapq import nlargest
from itertools import chain, count
import os
from pathlib import Path
import re
import sys
from typing import IO, TextIO
from weakref import ref

import portalocker

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def captured(sink: Path | TextIO, service: str, retained: int, /) -> Generator[None]:
    """Sends the traceback of a fatal error to a stream, or to `<service>.<pid>.crash.log` in a folder.

    A process holds a lock on its file while it lives, so entry can tell the files of dead processes. It keeps the newest `retained` that hold a dump and removes the others.
    Containers and machines sharing the folder can have one process id, and a file another process holds sends this one to `<service>.<pid>.1.crash.log` and on.
    A forked child opens a file of its own. Python takes back no call registered for a fork, so that one knows the scope weakly and does nothing after it.
    A stream without a file descriptor, as a notebook or a test has, receives no traceback.
    """
    restore = faulthandler.disable if sys.__stderr__ is None or not faulthandler.is_enabled() else partial(faulthandler.enable, sys.__stderr__)
    with ExitStack() as files:
        try:
            match sink:
                case Path() as folder:
                    named = re.compile(rf"{re.escape(service)}\.\d+(\.\d+)?\.crash\.log")
                    ended = {path: written for path in folder.iterdir() if named.fullmatch(path.name) and (written := _written(path)) is not None}
                    for path in ended.keys() - nlargest(retained, (path for path, written in ended.items() if written), key=ended.__getitem__):
                        _remove(path)

                    def reopen() -> None:
                        files.close()
                        faulthandler.enable(files.enter_context(_opened(folder, service)))

                    if hasattr(os, "register_at_fork"):
                        scoped = ref(reopen)
                        os.register_at_fork(after_in_child=lambda: (call := scoped()) is None or call())
                    reopen()
                case _ if _has_descriptor(sink):
                    faulthandler.enable(sink)
                case _:
                    pass
            yield
        finally:
            restore()


@contextmanager
def _opened(folder: Path, service: str, /) -> Generator[IO[bytes]]:
    """Holds the crash file of this process, and removes it where the process leaves no dump."""
    pid = os.getpid()
    paths = (folder / f"{service}.{pid}{number}.crash.log" for number in chain(("",), map(".{}".format, count(1))))
    path, held = next((path, held) for path in paths if (held := _locked(path)) is not None)
    try:
        yield held
    finally:
        with held:
            empty = os.fstat(held.fileno()).st_size == 0
        if pid == os.getpid() and empty:
            path.unlink(missing_ok=True)


def _locked(path: Path, /) -> IO[bytes] | None:
    try:
        return portalocker.Lock(path, "ab", fail_when_locked=True).acquire()
    except portalocker.AlreadyLocked:
        return None


def _written(path: Path, /) -> int | None:
    """Returns when a dead process wrote its dump, zero where it left none, and `None` for the file of a live process or of another user."""
    try:
        with portalocker.Lock(path, "rb", fail_when_locked=True) as probe:
            state = os.fstat(probe.fileno())
    except (portalocker.AlreadyLocked, FileNotFoundError, PermissionError):
        return None
    return state.st_mtime_ns if state.st_size else 0


def _remove(path: Path, /) -> None:
    try:
        path.unlink(missing_ok=True)
    except PermissionError:
        return


def _has_descriptor(stream: TextIO, /) -> bool:
    try:
        return stream.fileno() >= 0
    except (AttributeError, OSError):
        return False


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
