"""Tracebacks of a process that dies in native code, in a file of its own."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
import faulthandler
from functools import cache
from heapq import nlargest
import os
from pathlib import Path
import re
from typing import IO, TextIO

import portalocker

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def captured(sink: Path | TextIO, service: str, retained: int, /) -> Generator[None]:
    """Sends the traceback of a fatal error to a stream, or to `<service>.<pid>.crash.log` in a folder.

    A process holds a lock on its file while it lives, so entry can tell the files of dead processes. It keeps the newest `retained` that hold a dump and removes the others.
    A forked child opens a file of its own.
    """
    restore = faulthandler.enable if faulthandler.is_enabled() else faulthandler.disable
    with ExitStack() as files, ExitStack() as scope:
        match sink:
            case Path() as folder:

                def crash(pid: int, /) -> Path:
                    return folder / f"{service}.{pid}.crash.log"

                @contextmanager
                def opened() -> Generator[IO[bytes]]:
                    pid = os.getpid()
                    path = crash(pid)
                    held = portalocker.Lock(path, "ab", flags=portalocker.LockFlags.EXCLUSIVE).acquire()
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

                named = re.compile(rf"{re.escape(service)}\.\d+\.crash\.log")
                current = crash(os.getpid())
                ended = {path: held for path in folder.iterdir() if path != current and named.fullmatch(path.name) and (held := _abandoned(path)) is not None}
                kept = nlargest(retained, (path for path, held in ended.items() if held.st_size), key=lambda path: ended[path].st_mtime_ns)
                for path in ended.keys() - kept:
                    path.unlink(missing_ok=True)
                registrations = _fork_registrations()
                registrations.append(reopen)
                scope.callback(registrations.remove, reopen)
                reopen()
            case _:
                faulthandler.enable(sink)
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


def _abandoned(path: Path, /) -> os.stat_result | None:
    try:
        with portalocker.Lock(path, "rb", fail_when_locked=True) as probe:
            return os.fstat(probe.fileno())
    except (portalocker.AlreadyLocked, FileNotFoundError):
        return None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
