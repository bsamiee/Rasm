"""Exclusive ownership of a queue across processes."""

from collections.abc import Callable
from contextlib import ExitStack
from pathlib import Path

from expression import Error
import portalocker

from rasm.records.faults import Fault, Outcome, Reason
from rasm.render_jobs.errors import JobReason

# --- [OPERATIONS] -----------------------------------------------------------------------


def leased[T](path: Path, operation: Callable[[], Outcome[T]], *, wait: bool = False) -> Outcome[T]:
    """Runs the operation while this process alone holds the lock file, which stays on disk and frees itself when its holder exits.

    Args:
        path: Lock file, created with its folder.
        operation: Work done under the lease.
        wait: Whether to wait for another holder.

    Returns:
        What the operation answers, or a `LOCKED` fault while another process holds the file.
    """
    flags = portalocker.LockFlags.EXCLUSIVE if wait else portalocker.LockFlags.EXCLUSIVE | portalocker.LockFlags.NON_BLOCKING
    with ExitStack() as scope:
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            scope.enter_context(portalocker.Lock(path, mode="ab", flags=flags, fail_when_locked=True, raise_on_release_error=True))
        except portalocker.AlreadyLocked:
            return Error(Fault.of(JobReason.LOCKED, path, member="process"))
        except (OSError, portalocker.LockException) as error:
            return Error(Fault.of(Reason.FAILED, path, error))
        return operation()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["leased"]
