"""Faults raised where only a raise can report."""

from expression import Error, Ok
import pytest

from rasm.records.faults import Fault, Reason
from rasm.records.transactions import unwrap

# --- [TESTS] ----------------------------------------------------------------------------


def test_unwrap_raises_every_message_from_the_first_exception_a_fault_holds() -> None:
    """An undo step that fails keeps the traceback of its cause."""
    cause = OSError("drive is away")
    assert unwrap(Ok(3)) == 3
    with pytest.raises(RuntimeError, match=r"first failed\nsecond failed\. drive is away") as raised:
        unwrap(Error((*Fault.of(Reason.FAILED, "first"), *Fault.of(Reason.FAILED, "second", cause))))
    assert raised.value.__cause__ is cause
