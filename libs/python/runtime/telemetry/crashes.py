"""Tracebacks of a process that dies in native code, in a file of its own."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
import faulthandler
from functools import cache, partial
from itertools import chain, count
import os
from pathlib import Path
import re
import sys
from typing import IO, TextIO

import portalocker

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def captured(sink: Path | TextIO, service: str, retained: int, /) -> Generator[None]:
    """Sends the traceback of a fatal error to a stream, or to `<service>.<pid>.crash.log` in a folder.

    A process holds a lock on its file while it lives, so entry can tell the files of dead processes. It keeps the newest `retained` that hold a dump and removes the others.
    Containers and machines sharing the folder can have one process id, and a file another process holds sends this one to `<service>.<pid>.1.crash.log` and on.
    A forked child opens a file of its own. A stream without a file descriptor, as a notebook or a test has, receives no traceback.
    """
    restore = faulthandler.disable if sys.__stderr__ is None or not faulthandler.is_enabled() else partial(faulthandler.enable, sys.__stderr__)
    with ExitStack() as files, ExitStack() as scope:
        match sink:
            case Path() as folder:

                @contextmanager
                def opened() -> Generator[IO[bytes]]:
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

                def reopen() -> None:
                    files.close()
                    faulthandler.enable(files.enter_context(opened()))

                named = re.compile(rf"{re.escape(service)}\.\d+(\.\d+)?\.crash\.log")
                dumps = {path: ended.st_mtime_ns for path in folder.iterdir() if named.fullmatch(path.name) and (ended := _ended(path)) is not None}
                for path in sorted(dumps, key=lambda path: dumps[path], reverse=True)[retained:]:
                    _remove(path)
                registrations = _fork_registrations()
                registrations.append(reopen)
                scope.callback(registrations.remove, reopen)
                reopen()
            case _ if _has_descriptor(sink):
                faulthandler.enable(sink)
            case _:
                pass
        scope.callback(restore)
        yield


@cache
def _fork_registrations() -> list[Callable[[], None]]:
    registrations: list[Callable[[], None]] = []

    def reopen() -> None:
        if registrations:
            registrations[-1]()

    if hasattr(os, "register_at_fork"):
        os.register_at_fork(after_in_child=reopen)
    return registrations


def _locked(path: Path, /) -> IO[bytes] | None:
    try:
        return portalocker.Lock(path, "ab", fail_when_locked=True).acquire()
    except portalocker.AlreadyLocked:
        return None


def _ended(path: Path, /) -> os.stat_result | None:
    """Returns the state of a dump a dead process left, and removes a file it left empty. Another user's file it cannot open stays."""
    try:
        with portalocker.Lock(path, "rb", fail_when_locked=True) as probe:
            state = os.fstat(probe.fileno())
    except (portalocker.AlreadyLocked, FileNotFoundError, PermissionError):
        return None
    if state.st_size:
        return state
    _remove(path)
    return None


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
