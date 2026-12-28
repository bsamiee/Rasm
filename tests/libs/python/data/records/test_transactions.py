"""Undo steps of operations that succeed, fail, or belong to an outer scope."""

from contextlib import ExitStack

from expression import Error, Ok, Some
import pytest

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.transactions import commit, remove_on_exit, unwrap

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("outcome,inner", [(Ok("made"), []), (Error(Fault.of(Reason.FAILED, "step")), ["second", "first"])], ids=["success", "failure"])
def test_commit_drops_the_undo_steps_of_a_success_and_leaves_those_of_a_failure(outcome: Outcome[str], inner: list[str]) -> None:
    """Steps run in reverse as the rollback closes, and only for a failure."""
    undone: list[str] = []
    with ExitStack() as rollback:
        for name in ("first", "second"):
            settled = remove_on_exit(rollback, undone.append, Ok(name))
            assert settled == Ok(name)
        assert commit(outcome, rollback) == outcome
    assert undone == inner


def test_commit_hands_the_undo_steps_of_a_success_to_the_outer_scope() -> None:
    """An outer failure still undoes an inner operation that succeeded."""
    undone: list[str] = []
    with ExitStack() as outer:
        with ExitStack() as rollback:
            commit(remove_on_exit(rollback, undone.append, Ok("inner")), rollback, Some(outer))
        assert undone == []
    assert undone == ["inner"]


def test_unwrap_raises_every_message_from_the_first_exception_a_fault_holds() -> None:
    """An undo step that fails keeps the traceback of its cause."""
    cause = OSError("drive is away")
    assert unwrap(Ok(3)) == 3
    with pytest.raises(RuntimeError, match=r"first failed\nsecond failed\. drive is away") as raised:
        unwrap(Error((*Fault.of(Reason.FAILED, "first"), *Fault.of(Reason.FAILED, "second", cause))))
    assert raised.value.__cause__ is cause
