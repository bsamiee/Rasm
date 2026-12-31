"""Merging, capacity, and undo and redo steps of a dated history."""

from datetime import datetime, timedelta, timezone, UTC

from expression import NOTHING, Some
from hypothesis import given, strategies
import msgspec
import pytest

from rasm.records.history import Dated, History, Retention, Step

# --- [VALUES] ---------------------------------------------------------------------------

_START = datetime(2025, 6, 15, 12, tzinfo=UTC)
_VALUES = strategies.text(min_size=1, max_size=4)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _entry(value: str, seconds: float, /) -> Dated[str]:
    return Dated(moment=_START + timedelta(seconds=seconds), value=value)


# --- [TESTS] ----------------------------------------------------------------------------


def test_dated_requires_timezone_aware_moment() -> None:
    """`Dated` accepts timezone-aware timestamps (UTC or fixed offset) and refuses naive datetimes."""
    for moment in (_START, _START.astimezone(timezone(timedelta(hours=2)))):
        assert msgspec.convert({"moment": moment, "value": "a"}, Dated[str]) == Dated(moment=moment, value="a")
    naive = _START.replace(tzinfo=None)
    for invalid in (naive, naive.isoformat()):
        with pytest.raises(msgspec.ValidationError, match="timezone"):
            msgspec.convert({"moment": invalid, "value": "b"}, Dated[str])


@pytest.mark.parametrize(
    "delta,interval,future,values",
    [
        (0, 5, (), ("A", "old")),
        (4.999999, 5, (), ("A", "old")),
        (5, 5, (), ("B", "A", "old")),
        (8, 5, (), ("B", "A", "old")),
        (-1, 5, (), ("B", "A", "old")),
        (0, 0, (), ("B", "A", "old")),
        (1, 5, (_entry("F", 10),), ("B", "A", "old")),
    ],
)
def test_history_add_coalesces_strictly_inside_half_open_window_when_future_is_empty(delta: float, interval: float, future: tuple[Dated[str], ...], values: tuple[str, ...]) -> None:
    """Coalescing requires an empty future, a differing head, and a non-negative delta strictly below the interval."""
    start = History(past=(_entry("A", 0), _entry("old", -60)), future=future)
    incoming = _entry("B", delta)
    updated = start.add(incoming, Retention(interval=timedelta(seconds=interval)))
    assert (updated.future, tuple(entry.value for entry in updated.past), updated.past[0].moment) == ((), values, incoming.moment)


def test_history_add_deduplicates_older_entries_and_enforces_capacity() -> None:
    """Non-coalesced commits drop any older entry carrying the same value, wipe `future`, and truncate `past` to `retention.capacity`."""
    retention = Retention(capacity=3)
    first, last = _entry("A", 0), _entry("C", -20)
    history = History(past=(first, _entry("B", -10), last), future=(_entry("R", 30),))
    revisited = history.add(_entry("B", 10), retention)
    assert revisited == History(past=(_entry("B", 10), first, last))

    same_as_head = revisited.add(_entry("B", 11), retention)
    assert same_as_head == History(past=(_entry("B", 11), first, last))

    newest = _entry("D", 20)
    assert same_as_head.add(newest, retention) == History(past=(newest, _entry("B", 11), first))
    assert same_as_head.add(newest, Retention(capacity=0)) == History[str]()


def test_history_at_and_remove_follow_signed_one_based_offsets() -> None:
    """`at` resolves `+k` into `past`, `-k` into `future`, and `0` or out-of-range offsets to `NOTHING`; `remove` purges matching values from both stacks in order."""
    p1, p2, f1, f2 = _entry("p1", 0), _entry("dup", 1), _entry("dup", 2), _entry("f2", 3)
    history = History(past=(p1, p2), future=(f1, f2))

    assert tuple(map(history.at, range(-3, 4))) == (NOTHING, Some(f2), Some(f1), NOTHING, Some(p1), Some(p2), NOTHING)

    pruned = history.remove("dup")
    assert pruned == History(past=(p1,), future=(f2,))
    assert pruned.remove("absent") == pruned


@given(past_values=strategies.lists(_VALUES, min_size=1, max_size=6), future_values=strategies.lists(_VALUES, max_size=4), current_value=_VALUES, data=strategies.data())
def test_history_step_undo_then_redo_roundtrips_value_and_stacks(past_values: list[str], future_values: list[str], current_value: str, data: strategies.DataObject) -> None:
    """Within capacity, stepping `+k` into `past` and `-k` back from the applied history recovers `current.value` and both stacks, while the refused history gains `current` alone."""
    past = tuple(_entry(value, -seconds) for seconds, value in enumerate(past_values, 1))
    future = tuple(_entry(value, seconds) for seconds, value in enumerate(future_values, 1))
    current = _entry(current_value, 0)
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
    entries = tuple(_entry(f"v{i}", -i) for i in range(4))
    history = History(past=entries[:3], future=(entries[3],))
    current = _entry("now", 1)

    retention = Retention(capacity=5)
    assert tuple(history.step(offset, current, retention) for offset in (0, 4, -2)) == (NOTHING, NOTHING, NOTHING)

    assert history.step(3, current, Retention(capacity=2)) == Some(Step(value="v2", applied=History(future=(entries[1], entries[0])), refused=History(past=entries[:3], future=(current, entries[3]))))
