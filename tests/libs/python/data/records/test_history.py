"""Merging, capacity, and undo and redo steps of a dated history."""

import datetime

from expression import NOTHING, Some
from hypothesis import given, strategies
import msgspec
import pytest

from rasm.records.history import Dated, History, Retention, Step

# --- [VALUES] ---------------------------------------------------------------------------

_T0 = datetime.datetime(2025, 6, 15, 12, 0, 0, tzinfo=datetime.UTC)

# --- [TESTS] ----------------------------------------------------------------------------


def test_dated_requires_timezone_aware_moment() -> None:
    """`Dated` accepts timezone-aware timestamps (UTC or fixed offset) and refuses naive datetimes."""
    offset_moment = datetime.datetime(2025, 6, 15, 14, 0, tzinfo=datetime.timezone(datetime.timedelta(hours=2)))
    assert msgspec.convert({"moment": _T0, "value": "a"}, Dated[str]) == Dated(moment=_T0, value="a")
    assert msgspec.convert({"moment": offset_moment, "value": "b"}, Dated[str]) == Dated(moment=offset_moment, value="b")
    with pytest.raises(msgspec.ValidationError, match="timezone"):
        msgspec.convert({"moment": _T0.replace(tzinfo=None), "value": "c"}, Dated[str])
    with pytest.raises(msgspec.ValidationError, match="timezone"):
        msgspec.convert({"moment": "2025-06-15T12:00:00", "value": "d"}, Dated[str])


@pytest.mark.parametrize(
    "delta,interval,future,values",
    [
        (0, 5, (), ("A", "old")),
        (4.999999, 5, (), ("A", "old")),
        (5, 5, (), ("B", "A", "old")),
        (8, 5, (), ("B", "A", "old")),
        (-1, 5, (), ("B", "A", "old")),
        (0, 0, (), ("B", "A", "old")),
        (1, 5, (Dated(moment=_T0 + datetime.timedelta(seconds=10), value="F"),), ("B", "A", "old")),
    ],
)
def test_history_add_coalesces_strictly_inside_half_open_window_when_future_is_empty(delta: float, interval: float, future: tuple[Dated[str], ...], values: tuple[str, ...]) -> None:
    """Coalescing requires an empty future, a differing head, and a non-negative delta strictly below the interval."""
    start = History(past=(Dated(moment=_T0, value="A"), Dated(moment=_T0 - datetime.timedelta(minutes=1), value="old")), future=future)
    moment = _T0 + datetime.timedelta(seconds=delta)
    updated = start.add(Dated(moment=moment, value="B"), Retention(interval=datetime.timedelta(seconds=interval)))
    assert (updated.future, tuple(entry.value for entry in updated.past), updated.past[0].moment) == ((), values, moment)


def test_history_add_deduplicates_older_entries_and_enforces_capacity() -> None:
    """Non-coalesced commits drop any older entry carrying the same value, wipe `future`, and truncate `past` to `retention.capacity`."""
    retention = Retention(capacity=3, interval=datetime.timedelta(seconds=5))
    history = History(
        past=(Dated(moment=_T0, value="A"), Dated(moment=_T0 - datetime.timedelta(seconds=10), value="B"), Dated(moment=_T0 - datetime.timedelta(seconds=20), value="C")),
        future=(Dated(moment=_T0 + datetime.timedelta(seconds=30), value="R"),),
    )
    revisited = history.add(Dated(moment=_T0 + datetime.timedelta(seconds=10), value="B"), retention)
    assert not revisited.future
    assert tuple(entry.value for entry in revisited.past) == ("B", "A", "C")

    same_as_head = revisited.add(Dated(moment=_T0 + datetime.timedelta(seconds=11), value="B"), retention)
    assert tuple(entry.value for entry in same_as_head.past) == ("B", "A", "C")
    assert same_as_head.past[0].moment == _T0 + datetime.timedelta(seconds=11)

    capped = same_as_head.add(Dated(moment=_T0 + datetime.timedelta(seconds=20), value="D"), retention)
    assert tuple(entry.value for entry in capped.past) == ("D", "B", "A")
    assert same_as_head.add(Dated(moment=_T0 + datetime.timedelta(seconds=20), value="D"), Retention(capacity=0)).past == ()


def test_history_at_and_remove_follow_signed_one_based_offsets() -> None:
    """`at` resolves `+k` into `past`, `-k` into `future`, and `0` or out-of-range offsets to `NOTHING`; `remove` purges matching values from both stacks in order."""
    p1, p2 = Dated(moment=_T0, value="p1"), Dated(moment=_T0 + datetime.timedelta(seconds=1), value="dup")
    f1, f2 = Dated(moment=_T0 + datetime.timedelta(seconds=2), value="dup"), Dated(moment=_T0 + datetime.timedelta(seconds=3), value="f2")
    history = History(past=(p1, p2), future=(f1, f2))

    assert (history.at(0), history.at(1), history.at(2), history.at(3)) == (NOTHING, Some(p1), Some(p2), NOTHING)
    assert (history.at(-1), history.at(-2), history.at(-3)) == (Some(f1), Some(f2), NOTHING)

    pruned = history.remove("dup")
    assert (pruned.past, pruned.future) == ((p1,), (f2,))
    assert pruned.remove("absent") == pruned


@given(
    past_values=strategies.lists(strategies.text(min_size=1, max_size=4), min_size=1, max_size=6),
    future_values=strategies.lists(strategies.text(min_size=1, max_size=4), max_size=4),
    current_value=strategies.text(min_size=1, max_size=4),
    data=strategies.data(),
)
def test_history_step_undo_then_redo_roundtrips_value_and_stacks(past_values: list[str], future_values: list[str], current_value: str, data: strategies.DataObject) -> None:
    """Within capacity, stepping `+k` into `past` and `-k` back from the applied history recovers `current.value` and both stacks, while the refused history gains `current` alone."""
    past = tuple(Dated(moment=_T0 - datetime.timedelta(seconds=i + 1), value=value) for i, value in enumerate(past_values))
    future = tuple(Dated(moment=_T0 + datetime.timedelta(seconds=i + 1), value=value) for i, value in enumerate(future_values))
    current = Dated(moment=_T0, value=current_value)
    offset = data.draw(strategies.integers(min_value=1, max_value=len(past)))
    retention = Retention(capacity=len(past) + len(future) + 2)
    history = History(past=past, future=future)

    stepped = history.step(offset, current, retention)
    assert isinstance(stepped, Some)
    undo = stepped.value
    assert (undo.value, undo.refused) == (past[offset - 1].value, History(past=past, future=(current, *future)))

    returned = undo.applied.step(-offset, past[offset - 1], retention)
    assert returned.map(lambda redo: (redo.value, redo.applied)) == Some((current.value, history))


def test_history_step_rejects_out_of_bounds_and_caps_far_stack() -> None:
    """`step` returns `NOTHING` at zero or beyond either stack, and caps the far stack at `retention.capacity`."""
    entries = tuple(Dated(moment=_T0 - datetime.timedelta(seconds=i), value=f"v{i}") for i in range(4))
    history = History(past=entries[:3], future=(entries[3],))
    current = Dated(moment=_T0 + datetime.timedelta(seconds=1), value="now")

    retention = Retention(capacity=5)
    assert tuple(history.step(offset, current, retention) for offset in (0, 4, -2)) == (NOTHING, NOTHING, NOTHING)

    assert history.step(3, current, Retention(capacity=2)) == Some(Step(value="v2", applied=History(future=(entries[1], entries[0])), refused=History(past=entries[:3], future=(current, entries[3]))))
