"""Exclusion between holders of one lock file, waits with a limit, and drives that share or refuse locks."""

from datetime import timedelta
import errno
from pathlib import Path
import sys
import threading

from expression import Error, Ok
import portalocker
import pytest

from rasm.records.faults import Fault, Reason
from rasm.records.locks import with_lock
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_with_lock_refuses_while_another_holder_has_the_file_and_runs_once_it_is_free(tmp_path: Path) -> None:
    """A zero timeout tries once, the operation stays unrun under a foreign lock, and the lock is free again after a fault."""
    path = tmp_path / "queue" / "held"
    assert settled(with_lock(path, lambda: Ok("first"))) == "first"
    with portalocker.Lock(path, "ab"):
        refused(with_lock(path, lambda: pytest.fail("A held lock must leave the operation unrun"), timeout=timedelta()), Reason.LOCKED, subject=str(path))
    refusal = Fault.of(Reason.FAILED, "work")
    assert with_lock(path, lambda: Error(refusal), timeout=timedelta()) == Error(refusal)
    assert settled(with_lock(path, lambda: Ok("next"), timeout=timedelta())) == "next"


def test_with_lock_waits_until_the_holder_lets_go(tmp_path: Path) -> None:
    """A wait without a limit ends with the holder, even where the system would answer a blocking lock at once."""
    path = tmp_path / "held"
    entered, order = threading.Event(), list[str]()

    def waiting() -> None:
        entered.set()
        settled(with_lock(path, lambda: Ok(order.append("waiter"))))

    waiter = threading.Thread(target=waiting)
    with portalocker.Lock(path, "ab"):
        waiter.start()
        assert entered.wait(10)
        order.append("holder")
    waiter.join(10)
    assert order == ["holder", "waiter"]


def test_with_lock_excludes_threads_where_the_drive_grants_one_process_two_locks(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """SMB drives of macOS give a second exclusive lock to the process that holds the first, so threads exclude each other without the drive."""
    monkeypatch.setattr("portalocker.portalocker.LOCKER", (lambda *_: None, lambda *_: None))
    path = tmp_path / "held"
    nested = with_lock(path, lambda: with_lock(path, lambda: Ok("second"), timeout=timedelta()))
    refused(nested, Reason.LOCKED, subject=str(path))


def test_with_lock_leaves_the_operation_unrun_where_the_drive_takes_no_lock(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """A drive without locks answers a fault at once, as work run without exclusion could lose a change."""

    def lockless(*_: object) -> None:
        raise OSError(errno.ENOLCK, "No locks available")

    monkeypatch.setattr("portalocker.portalocker.LOCKER", lockless)
    (fault,) = refused(with_lock(tmp_path / "held", lambda: pytest.fail("A lockless drive must leave the operation unrun")), Reason.UNWRITABLE, cause=OSError)
    assert fault.message.endswith("No locks available")


@pytest.mark.skipif(sys.platform == "win32", reason="Windows folders carry no permission bits")
@pytest.mark.parametrize("folder,file", [(0o775, 0o664), (0o755, 0o644), (0o700, 0o600)])
def test_with_lock_opens_its_file_to_everyone_who_can_write_in_the_folder(tmp_path: Path, folder: int, file: int) -> None:
    """A lock on a network drive needs a writable file, so neither a colleague's umask nor a first use cut short must keep the rest of a group out."""
    shared = tmp_path / "shared"
    shared.mkdir()
    shared.chmod(folder)
    (shared / "narrow").touch(0o600)
    for name in ("held", "narrow"):
        settled(with_lock(shared / name, lambda: Ok(None)))
        assert (shared / name).stat().st_mode & 0o777 == file
