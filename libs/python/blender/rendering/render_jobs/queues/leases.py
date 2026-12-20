"""Exclusive ownership of queue and worker files."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from pathlib import Path

from expression import Error
import portalocker
from portalocker.utils import LOCK_METHOD

from rasm.records.faults import Fault, Outcome, Reason
from rasm.render_jobs.errors import JobReason

# --- [OPERATIONS] ----------------------------------------------------------------------


@contextmanager
def locked(path: Path, *, flags: portalocker.LockFlags = LOCK_METHOD) -> Generator[bool]:
    """Grants exclusive ownership of a stable file while its descriptor stays open."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with ExitStack() as scope:
        try:
            scope.enter_context(portalocker.Lock(path, mode="ab", flags=flags, fail_when_locked=True, raise_on_release_error=True))
        except portalocker.AlreadyLocked:
            yield False
        else:
            yield True


def leased[T](path: Path, operation: Callable[[], Outcome[T]], *, flags: portalocker.LockFlags = LOCK_METHOD) -> Outcome[T]:
    """Runs the operation only while the queue lease is held."""
    with ExitStack() as scope:
        try:
            acquired = scope.enter_context(locked(path, flags=flags))
        except (OSError, portalocker.LockException) as error:
            return Error(Fault.of(Reason.FAILED, path, error))
        return operation() if acquired else Error(Fault.of(JobReason.LOCKED, path, member="exclusive queue ownership"))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["leased", "locked"]
