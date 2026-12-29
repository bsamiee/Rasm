"""Waits, exclusion and permissions of a lock on network drives."""

from datetime import timedelta
from pathlib import Path
import sys

from expression import Ok
import portalocker.portalocker
import pytest

from rasm.records.faults import Reason
from rasm.records.locks import with_lock
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_with_lock_asks_again_where_the_drive_answers_a_waiting_lock_at_once(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """MacOS refuses a lock on an SMB drive at once even when asked to wait, so the wait for another holder is a row of requests."""
    refusals = ["held", "held"]

    def lock(*_: object) -> None:
        if refusals:
            raise portalocker.AlreadyLocked(refusals.pop())

    monkeypatch.setattr(portalocker.portalocker, "LOCKER", (lock, lambda *_: None))
    assert settled(with_lock(tmp_path / "held", lambda: Ok(len(refusals)))) == 0


def test_with_lock_excludes_threads_where_the_drive_grants_one_process_two_locks(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """SMB drives of macOS give a second exclusive lock to the process that holds the first, so threads exclude each other without the drive."""
    monkeypatch.setattr(portalocker.portalocker, "LOCKER", (lambda *_: None, lambda *_: None))
    path = tmp_path / "held"
    nested = with_lock(path, lambda: with_lock(path, lambda: Ok("second"), timeout=timedelta()))
    refused(nested, Reason.LOCKED, subject=str(path))


@pytest.mark.skipif(sys.platform == "win32", reason="Windows folders carry no permission bits")
def test_with_lock_opens_its_file_to_everyone_who_can_write_in_the_folder(tmp_path: Path) -> None:
    """A lock on a network drive needs a writable file, so neither a colleague's umask nor a first use cut short must keep the rest of a group out."""
    shared = tmp_path / "shared"
    shared.mkdir()
    shared.chmod(0o775)
    (shared / "narrow").touch(0o600)
    for name in ("held", "narrow"):
        settled(with_lock(shared / name, lambda: Ok(None)))
        assert (shared / name).stat().st_mode & 0o777 == 0o664
