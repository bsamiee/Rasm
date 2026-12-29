"""Fault templates, value rendering through `shown`, order-preserving result accumulation, and typed narrowing."""

from datetime import date, datetime, UTC
from enum import StrEnum
import os
from pathlib import Path

from expression import EffectError, Error, NOTHING, Ok
from hypothesis import example, given, strategies
import numpy
import pytest

from rasm.records.faults import accumulated, combined, completed, converted_value, Fault, Outcome, Reason, shown, typed
from rasm.records.fields import Positive
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class _CustomReason(StrEnum):
    TRANSLATED = "{subject} rejected {member} because {cause!r}"


class _Outer:
    class Inner:
        pass


class _BytesPath:
    def __fspath__(self) -> bytes:
        return b"bytes/path.bin"


# --- [TESTS] ----------------------------------------------------------------------------

# --- [RENDERING]


@pytest.mark.parametrize(
    "reason,subject,member,cause,expected",
    [
        (Reason.OUTSIDE, "width", "at least 1", 0, "width accepts at least 1, not 0"),
        (Reason.OUTSIDE, "width", "at least 1", None, "width accepts at least 1, not None"),
        (Reason.INVALID, "scene.json", None, None, "scene.json is invalid"),
        (Reason.INVALID, "scene.json", None, ValueError("trailing comma"), "scene.json is invalid. trailing comma"),
        (Reason.ABSENT, "archive", "manifest", "deleted", "archive holds no manifest. deleted"),
        (_CustomReason.TRANSLATED, "item", "tag", "bad", "item rejected tag because 'bad'"),
    ],
)
def test_fault_filled_renders_placeholder_and_appended_causes(reason: StrEnum, subject: str, member: str | None, cause: object | None, expected: str) -> None:
    """Templates naming `{cause}` substitute it in place, while templates omitting `{cause}` append a non-None cause as a following sentence and omit a `None` cause."""
    fault = Fault(reason=reason, subject=subject, member=member, cause=cause)
    assert fault.message == expected


def test_fault_filled_renders_nested_exception_groups_in_full() -> None:
    """A `BaseExceptionGroup` cause renders its full nested sub-exception tree without a trailing newline."""
    group = ExceptionGroup("batch", [ValueError("first"), ExceptionGroup("nested", [KeyError("missing"), OSError("io")])])
    rendered = Fault(reason=Reason.FAILED, subject="commit", cause=group).message
    assert rendered.startswith("commit failed. ")
    assert not rendered.endswith("\n")
    assert all(part in rendered for part in ("ExceptionGroup: batch", "ValueError: first", "ExceptionGroup: nested", "KeyError: 'missing'", "OSError: io"))


def test_fault_of_formats_subject_and_member_while_keeping_raw_cause() -> None:
    """`Fault.of` renders `subject` and `member` immediately via `shown`, returns a 1-tuple, and keeps the raw `cause` object intact."""
    error = ValueError("bad")
    faults = Fault.of(Reason.OUTSIDE, Path("/var/data/scene.blend"), error, member=_Outer.Inner)
    assert faults == (Fault(reason=Reason.OUTSIDE, subject="/var/data/scene.blend", member="_Outer.Inner", cause=error),)
    assert faults[0].filled(_CustomReason.TRANSLATED) == "/var/data/scene.blend rejected _Outer.Inner because ValueError('bad')"

    assert Fault.of(Reason.INVALID, accumulated) == (Fault(reason=Reason.INVALID, subject="accumulated"),)


@pytest.mark.parametrize(
    "value,expected",
    [
        pytest.param("x" * 200, "x" * 200, id="long-string"),
        (Path("/var/data/file.json"), "/var/data/file.json"),
        (_BytesPath(), "bytes/path.bin"),
        (_Outer.Inner, "_Outer.Inner"),
        (accumulated, "accumulated"),
        (date(2025, 3, 14), "2025-03-14"),
        (datetime(2025, 3, 14, 9, 26, 53, tzinfo=UTC), "2025-03-14 09:26:53+00:00"),
        (numpy.array([1, 2, 3]), "[1 2 3]"),
    ],
)
def test_shown_dispatches_each_registered_kind_without_truncating_strings(value: object, expected: str) -> None:
    """`shown` formats strings, `PathLike`s, types, functions, dates, and NumPy arrays through their registered handlers without quoting or truncating long strings."""
    assert shown(value) == expected


def test_fault_message_names_any_file_in_text_a_log_can_store() -> None:
    """A byte of a name in another encoding reads as an escape, and Persian letters beside it as they are."""
    path = Path(os.fsdecode("/looks/نور-".encode() + b"\xd3.json"))
    assert {Fault.of(Reason.UNREADABLE, subject)[0].message for subject in (path, str(path))} == {"/looks/نور-\\udcd3.json is unreadable"}


def test_shown_bounds_large_containers_while_preserving_long_element_strings() -> None:
    """Unregistered containers use `reprlib` element limits (`...`) while keeping arbitrarily long string items intact."""
    long_token = "k" * 120
    rendered_list = shown([long_token, *range(20)])
    assert "..." in rendered_list
    assert long_token in rendered_list

    rendered_dict = shown({f"k{i}": i for i in range(10)})
    assert "..." in rendered_dict


# --- [OUTCOMES]


@given(
    items=strategies.lists(
        strategies.one_of(
            strategies.integers().map(Ok),
            strategies.lists(strategies.text(min_size=1, max_size=8), min_size=1, max_size=3).map(
                lambda labels: Error((Fault(reason=Reason.INVALID, subject=labels[0]), *(Fault(reason=Reason.INVALID, subject=label) for label in labels[1:])))
            ),
        ),
        max_size=12,
    )
)
@example(items=[])
def test_accumulated_preserves_values_or_flattens_every_fault_in_order(items: list[Outcome[int]]) -> None:
    """`accumulated` returns all `Ok` values in order when every item succeeds, or flattens every `Fault` from every `Error` in input order when any item fails."""
    expected_faults = tuple(fault for item in items if isinstance(item, Error) for fault in item.error)
    outcome = accumulated(iter(items))
    assert outcome == (Error(expected_faults) if expected_faults else Ok(tuple(item.ok for item in items if isinstance(item, Ok))))


def test_combined_passes_each_value_as_an_argument_and_keeps_every_fault_in_argument_order() -> None:
    """`map` and `bind` receive the values in argument order, a failed step answers its own fault, and any failed argument leaves both uncalled with every fault kept."""
    first, second, third = (Fault(reason=Reason.INVALID, subject=subject) for subject in ("a", "b", "c"))
    pair = combined(Ok(1), Ok("two"))
    assert settled(pair.outcome) == (1, "two")
    assert settled(pair.map(lambda count, name: name * count)) == "two"
    assert pair.bind(lambda _count, _name: Error((first,))) == Error((first,))

    failed = combined(Error((first,)), Ok(2), Error((second, third)), Ok(4))
    assert failed.outcome == Error((first, second, third))
    assert failed.map(lambda *_: pytest.fail("Faults must leave the values unread")) == Error((first, second, third))
    assert failed.bind(lambda *_: pytest.fail("Faults must leave the step unrun")) == Error((first, second, third))


def test_completed_lets_a_defect_in_its_source_out() -> None:
    """A source that unpacks an absent option raises, in place of an answer that is no outcome."""
    with pytest.raises(EffectError):
        completed(Ok(value) for option in (NOTHING,) for value in (*option,))


def test_typed_narrows_exact_and_subclass_values_and_refuses_mismatches() -> None:
    """`typed` returns `Ok` for exact instances and subclasses, and an `OUTSIDE` fault naming the expected type as `member` and runtime class as `cause` otherwise."""
    moment = datetime(2025, 3, 14, tzinfo=UTC)
    assert settled(typed(datetime, "timestamp", moment)) is moment
    assert settled(typed(date, "timestamp", moment)) is moment

    faults = refused(typed(datetime, Path("event.json"), moment.date()), Reason.OUTSIDE, subject="event.json")
    assert faults == (Fault(reason=Reason.OUTSIDE, subject="event.json", member="datetime", cause=date),)


def test_converted_value_reports_the_constraint_a_value_misses() -> None:
    """The sentence of msgspec follows the refusal as its cause, in place of a value the subject would accept."""
    fault, *others = refused(converted_value(Positive, "width", -1.0), Reason.INVALID, subject="width")
    assert not others
    assert fault.message.startswith("width is invalid. Expected `float` >= ")
