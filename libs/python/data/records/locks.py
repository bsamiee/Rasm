"""Locks that one process or thread holds at a time, on local and network drives."""

__lazy_modules__ = ("portalocker",)

from collections.abc import Callable
from contextlib import ExitStack
from datetime import timedelta
import errno
import os
from pathlib import Path
import sys
import threading
import time
from typing import Final
from weakref import WeakValueDictionary

from expression import Error, Ok
import portalocker

from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

LOCK_WAIT: Final = timedelta(seconds=30)

_THREAD_LOCKS: Final = WeakValueDictionary[str, threading.Lock]()
_THREAD_LOCKS_GUARD: Final = threading.Lock()

# --- [OPERATIONS] -----------------------------------------------------------------------


def with_lock[T](path: Path, operation: Callable[[], Outcome[T]], /, *, timeout: timedelta = LOCK_WAIT) -> Outcome[T]:
    """Runs an operation while no other process or thread runs one under the same path.

    The lock file is created with its folder, open to everyone who can write there, and stays when the operation ends:
    removing it would let a machine whose view of the folder is older lock a file that is gone. The system frees the
    lock when its holder exits, and a network drive once it has heard nothing from the holder's machine for a while. A
    machine cut off that long loses its lock with the operation still running, which `RecordFile.update` makes up for.
    An operation that takes the same path again waits for itself.

    Args:
        path: Lock file.
        operation: Work done under the lock.
        timeout: Longest wait for another holder. Zero tries once, `timedelta.max` waits without a limit.

    Returns:
        What the operation answers, a `LOCKED` fault when the wait ends first, or an `UNWRITABLE` fault where the drive takes no lock.
    """
    with ExitStack() as scope:
        return hold_lock(scope, path, timeout=timeout).bind(lambda _: operation())


def hold_lock(scope: ExitStack, path: Path, /, *, shared: bool = False, timeout: timedelta = LOCK_WAIT) -> Outcome[None]:
    """Holds a file lock for a scope. Shared readers can work together while an exclusive writer waits for all of them to leave."""
    limit, started = max(0.0, timeout.total_seconds()), time.monotonic()
    flags = portalocker.LOCK_SH if shared else portalocker.LOCK_EX
    with ExitStack() as acquired:
        if not shared:
            with _THREAD_LOCKS_GUARD:
                thread_lock = _THREAD_LOCKS.setdefault(os.path.abspath(path), threading.Lock())
            if not thread_lock.acquire(timeout=min(limit, threading.TIMEOUT_MAX)):
                return Error(Fault.of(Reason.LOCKED, path))
            acquired.callback(thread_lock.release)
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            lock = portalocker.Lock(path, "a+b" if shared else "ab", flags=flags | portalocker.LOCK_NB, timeout=max(0.0, limit - (time.monotonic() - started)), opener=_opened)
            acquired.enter_context(lock)
        except portalocker.AlreadyLocked:
            return Error(Fault.of(Reason.LOCKED, path))
        except (portalocker.LockException, OSError) as error:
            return Error(Fault.of(Reason.UNWRITABLE, path, error.__cause__ or error))
        scope.enter_context(acquired.pop_all())
        return Ok(None)


def _opened(name: str, flags: int, /) -> int:
    """Opens a lock file with the read and write permissions of its folder, as a lock on a network drive needs a file its holder can write."""
    shared = Path(name).parent.stat().st_mode & 0o666
    descriptor = os.open(name, flags, shared)
    try:
        entry = os.fstat(descriptor)
        if sys.platform != "win32" and entry.st_uid == os.geteuid() and entry.st_mode & 0o777 != shared:
            os.fchmod(descriptor, shared)
    except OSError as error:
        if error.errno in {errno.ENOTSUP, errno.EOPNOTSUPP, errno.EPERM, errno.EACCES}:
            return descriptor
        os.close(descriptor)
        raise
    return descriptor


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["hold_lock", "with_lock"]
