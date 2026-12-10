"""Fault templates, value rendering through `shown`, order-preserving result accumulation, and typed narrowing."""

from datetime import date, datetime, UTC
from enum import StrEnum
import os
from pathlib import Path
from typing import final

from expression import Error, Ok
from hypothesis import given, strategies
import numpy as np
import pytest

from rasm_records import accumulated, Fault, Outcome, paired, Reason, shown, typed
from rasm_testing import settled

# --- [TYPES] ----------------------------------------------------------------------------


class _CustomReason(StrEnum):
    TRANSLATED = "{subject} rejected {member} because {cause!r}"
    PLAIN = "{subject} failed check on {member}"


# --- [MODELS] ---------------------------------------------------------------------------


class _Outer:
    class Inner:
        pass


class _CustomPath:
    def __init__(self, raw: str | bytes, /) -> None:
        self._raw = raw

    def __fspath__(self) -> str | bytes:
        return self._raw


class _Animal:
    pass


@final
class _Dog(_Animal):
    pass


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RENDERING]


def _sample_function() -> None:
    return None


@pytest.mark.parametrize(
    "reason,subject,member,cause,expected",
    [
        (Reason.OUTSIDE, "width", "at least 1", 0, "width accepts at least 1, not 0"),
        (Reason.OUTSIDE, "width", "at least 1", None, "width accepts at least 1, not None"),
        (Reason.INVALID, "scene.json", None, None, "scene.json is invalid"),
        (Reason.INVALID, "scene.json", None, ValueError("trailing comma"), "scene.json is invalid. trailing comma"),
        (Reason.ABSENT, "archive", "manifest", None, "archive holds no manifest"),
        (Reason.ABSENT, "archive", "manifest", "deleted", "archive holds no manifest. deleted"),
        (Reason.UNMET, "shader", "metal4", None, "shader misses metal4"),
        (Reason.FAILED, "export", None, RuntimeError("exit 2"), "export failed. exit 2"),
        (Reason.UNREADABLE, "config.toml", None, None, "config.toml is unreadable"),
        (Reason.UNREADABLE, "config.toml", None, FileNotFoundError("gone"), "config.toml is unreadable. gone"),
        (Reason.UNWRITABLE, "out.exr", None, PermissionError("denied"), "out.exr is unwritable. denied"),
        (_CustomReason.TRANSLATED, "item", "tag", "bad", "item rejected tag because 'bad'"),
        (_CustomReason.PLAIN, "item", "tag", "stale", "item failed check on tag. stale"),
        (_CustomReason.PLAIN, "item", "tag", None, "item failed check on tag"),
    ],
)
def test_fault_filled_renders_each_reason_and_cause_placement(reason: StrEnum, subject: str, member: str | None, cause: object | None, expected: str) -> None:
    """Templates naming `{cause}` substitute it in place, while templates omitting `{cause}` append a non-None cause as a following sentence and omit a `None` cause."""
    fault = Fault(reason=reason, subject=subject, member=member, cause=cause)
    assert fault.message == expected
    assert fault.filled(reason) == expected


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
    assert faults[0].cause is error

    without_member = Fault.of(Reason.INVALID, _sample_function)
    assert without_member == (Fault(reason=Reason.INVALID, subject="_sample_function", member=None, cause=None),)


@pytest.mark.parametrize(
    "value,expected",
    [
        ("plain text", "plain text"),
        ("x" * 200, "x" * 200),
        (Path("/var/data/file.json"), "/var/data/file.json"),
        (_CustomPath("relative/path.toml"), "relative/path.toml"),
        (_CustomPath(b"bytes/path.bin"), os.fsdecode(b"bytes/path.bin")),
        (_Outer.Inner, "_Outer.Inner"),
        (_sample_function, "_sample_function"),
        (date(2025, 3, 14), "2025-03-14"),
        (datetime(2025, 3, 14, 9, 26, 53, tzinfo=UTC), "2025-03-14 09:26:53+00:00"),
        (np.array([1, 2, 3]), str(np.array([1, 2, 3]))),
    ],
)
def test_shown_dispatches_each_registered_kind_without_truncating_strings(value: object, expected: str) -> None:
    """`shown` formats strings, `PathLike`s, types, functions, dates, and NumPy arrays through their registered handlers without quoting or truncating long strings."""
    assert shown(value) == expected


def test_shown_bounds_large_containers_while_preserving_long_element_strings() -> None:
    """Unregistered containers use `reprlib` element limits (`...`) while keeping arbitrarily long string items intact."""
    long_token = "k" * 120
    rendered_list = shown([long_token, *range(20)])
    assert "..." in rendered_list
    assert long_token in rendered_list

    rendered_dict = shown({f"k{i}": i for i in range(10)})
    assert "..." in rendered_dict


# --- [ACCUMULATION]


def test_accumulated_empty_iterable_is_ok_empty_tuple() -> None:
    """Accumulating an empty single-pass iterator returns `Ok(())`."""
    assert settled(accumulated(iter(()))) == ()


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
def test_accumulated_preserves_values_or_flattens_every_fault_in_order(items: list[Outcome[int]]) -> None:
    """`accumulated` returns all `Ok` values in order when every item succeeds, or flattens every `Fault` from every `Error` in input order when any item fails."""
    expected_faults = tuple(fault for item in items if isinstance(item, Error) for fault in item.error)
    outcome = accumulated(iter(items))
    match expected_faults:
        case ():
            assert outcome == Ok(tuple(item.ok for item in items if isinstance(item, Ok)))
        case _:
            assert outcome == Error(expected_faults)


def test_paired_combines_values_or_collects_every_fault_across_arities() -> None:
    """`paired` combines two through six outcomes into an ordered tuple on success and collects every fault in positional order on failure."""
    assert settled(paired(Ok(1), Ok("two"))) == (1, "two")
    assert settled(paired(Ok(1), Ok(2), Ok(3), Ok(4), Ok(5), Ok(6))) == (1, 2, 3, 4, 5, 6)

    f1 = Fault(reason=Reason.INVALID, subject="a")
    f2 = Fault(reason=Reason.ABSENT, subject="b", member="x")
    f3 = Fault(reason=Reason.FAILED, subject="c")
    assert paired(Error((f1,)), Ok(2), Error((f2, f3)), Ok(4)) == Error((f1, f2, f3))


# --- [NARROWING]


def test_typed_narrows_exact_and_subclass_values_and_refuses_mismatches() -> None:
    """`typed` returns `Ok` for exact instances and subclasses, and an `OUTSIDE` fault naming the expected type as `member` and runtime class as `cause` otherwise."""
    dog = _Dog()
    assert settled(typed(_Dog, "pet", dog)) is dog
    assert settled(typed(_Animal, "pet", dog)) is dog

    outcome = typed(_Dog, Path("pet.json"), _Animal())
    assert outcome == Error((Fault(reason=Reason.OUTSIDE, subject="pet.json", member="_Dog", cause=_Animal),))
