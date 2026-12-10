"""Field domain bounds, read-only `Frozen` array records, tagged `Case` unions, dated `History` transitions, `words`, and lens laws."""

import datetime
import math
import sys

from expression import identity, NOTHING, Option, Some
from hypothesis import given, strategies
import msgspec
import numpy as np
import numpy.typing as npt
import pytest

from rasm_records import amended, AtLeastOne, Bearing, Case, Count, Dated, Finite, focused, Frozen, History, Inclination, Lens, Name, NonNegative, Percent, Positive, Retention, Rgb, Unit, words

# --- [CONSTANTS] ------------------------------------------------------------------------

_T0 = datetime.datetime(2025, 6, 15, 12, 0, 0, tzinfo=datetime.UTC)
_SUBNORMAL = sys.float_info.min / 2.0

# --- [MODELS] ---------------------------------------------------------------------------


class _ArrayHolder(Frozen, frozen=True, kw_only=True):
    direct: npt.NDArray[np.float64]
    optional: Option[npt.NDArray[np.int32]] = NOTHING
    label: str = "plane"


class _Circle(Case, frozen=True, kw_only=True):
    radius: Positive


class _Box(Case, frozen=True, kw_only=True):
    width: Positive
    height: Positive


class _BaseItem(msgspec.Struct, frozen=True, kw_only=True):
    score: int


class _DerivedItem(_BaseItem, frozen=True, kw_only=True):
    tag: str


class _OtherStruct(msgspec.Struct, frozen=True, kw_only=True):
    score: int


class _Scene(msgspec.Struct, frozen=True, kw_only=True):
    title: str
    items: tuple[_DerivedItem, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DOMAINS]


@pytest.mark.parametrize(
    "domain,accepted,rejected",
    [
        (Finite, (0.0, -0.0, sys.float_info.min, -sys.float_info.max, sys.float_info.max, _SUBNORMAL), (math.inf, -math.inf, math.nan)),
        (Unit, (0.0, -0.0, 0.5, 1.0), (math.nextafter(0.0, -1.0), math.nextafter(1.0, 2.0), -0.1, 1.1, math.inf, math.nan)),
        (Percent, (0.0, -0.0, 50.0, 100.0), (math.nextafter(0.0, -1.0), math.nextafter(100.0, 101.0), -1.0, 100.5, math.inf, math.nan)),
        (Positive, (sys.float_info.min, 1.0, sys.float_info.max), (0.0, -0.0, _SUBNORMAL, -sys.float_info.min, -1.0, math.inf, math.nan)),
        (NonNegative, (0.0, -0.0, _SUBNORMAL, sys.float_info.min, sys.float_info.max), (math.nextafter(0.0, -1.0), -sys.float_info.min, -1.0, math.inf, math.nan)),
        (AtLeastOne, (1.0, 2.5, sys.float_info.max), (math.nextafter(1.0, 0.0), 0.0, -1.0, math.inf, math.nan)),
        (Bearing, (-math.pi, 0.0, math.pi), (math.nextafter(-math.pi, -4.0), math.nextafter(math.pi, 4.0), math.inf, math.nan)),
        (Inclination, (-math.pi / 2.0, 0.0, math.pi / 2.0), (math.nextafter(-math.pi / 2.0, -2.0), math.nextafter(math.pi / 2.0, 2.0), math.inf, math.nan)),
        (Rgb, ((0.0, 0.5, 1.0), (-sys.float_info.max, -0.0, sys.float_info.max)), ((0.0, 0.5), (0.0, 0.5, 1.0, 1.0), (math.nan, 0.0, 0.0), (0.0, math.inf, 0.0), (0.0, 0.0, -math.inf))),
        (Count, (1, 2, 10**9), (0, -1, -100, 1.5)),
        (Name, ("a", " ", "scene_01"), ("",)),
    ],
)
def test_domain_meta_bounds_accept_inclusive_limits_and_reject_outside_values(domain: object, accepted: tuple[object, ...], rejected: tuple[object, ...]) -> None:
    """Every domain alias accepts values up to and including its documented limits and refuses out-of-range, subnormal, non-finite, or wrong-arity values."""
    for value in accepted:
        assert msgspec.convert(value, domain) == value
    for value in rejected:
        with pytest.raises(msgspec.ValidationError, match=r".+"):
            msgspec.convert(value, domain)


def test_dated_requires_timezone_aware_moment() -> None:
    """`Dated` accepts timezone-aware timestamps (UTC or fixed offset) and refuses naive datetimes."""
    offset_moment = datetime.datetime(2025, 6, 15, 14, 0, tzinfo=datetime.timezone(datetime.timedelta(hours=2)))
    assert msgspec.convert({"moment": _T0, "value": "a"}, Dated[str]) == Dated(moment=_T0, value="a")
    assert msgspec.convert({"moment": offset_moment, "value": "b"}, Dated[str]) == Dated(moment=offset_moment, value="b")
    with pytest.raises(msgspec.ValidationError, match="timezone"):
        msgspec.convert({"moment": _T0.replace(tzinfo=None), "value": "c"}, Dated[str])
    with pytest.raises(msgspec.ValidationError, match="timezone"):
        msgspec.convert({"moment": "2025-06-15T12:00:00", "value": "d"}, Dated[str])


# --- [BASES]


def test_frozen_locks_direct_and_optional_arrays_while_preserving_other_fields() -> None:
    """`Frozen` marks direct and `Some`-wrapped `ndarray` fields read-only at construction while leaving `NOTHING` and scalar fields untouched."""
    direct = np.array([1.0, 2.0], dtype=np.float64)
    optional = np.array([3, 4], dtype=np.int32)
    holder = _ArrayHolder(direct=direct, optional=Some(optional), label="keep")
    absent = _ArrayHolder(direct=np.array([5.0], dtype=np.float64))

    assert not holder.direct.flags.writeable
    assert isinstance(holder.optional, Some)
    assert not holder.optional.value.flags.writeable
    assert (holder.label, absent.optional) == ("keep", NOTHING)
    assert holder != _ArrayHolder(direct=np.array([1.0, 2.0], dtype=np.float64), optional=Some(np.array([3, 4], dtype=np.int32)), label="keep")

    with pytest.raises(ValueError, match="read-only"):
        holder.direct[0] = 9.0
    with pytest.raises(ValueError, match="read-only"):
        holder.optional.value[0] = 9


def test_case_union_roundtrips_with_class_name_kind_tag() -> None:
    """`Case` subclasses encode their exact class name under `kind` and decode back to the matching union variant."""
    shapes: tuple[_Circle | _Box, ...] = (_Circle(radius=2.5), _Box(width=3.0, height=4.0))
    encoded = msgspec.json.encode(shapes)
    assert [row["kind"] for row in msgspec.json.decode(encoded, type=list[dict[str, object]])] == ["_Circle", "_Box"]
    assert msgspec.json.decode(encoded, type=tuple[_Circle | _Box, ...]) == shapes


# --- [HISTORY]


@pytest.mark.parametrize(
    "delta,interval,future,expected_values,expected_head_moment",
    [
        (datetime.timedelta(0), datetime.timedelta(seconds=5), (), ("A", "old"), _T0),
        (datetime.timedelta(seconds=4, microseconds=999_999), datetime.timedelta(seconds=5), (), ("A", "old"), _T0 + datetime.timedelta(seconds=4, microseconds=999_999)),
        (datetime.timedelta(seconds=5), datetime.timedelta(seconds=5), (), ("B", "A", "old"), _T0 + datetime.timedelta(seconds=5)),
        (datetime.timedelta(seconds=8), datetime.timedelta(seconds=5), (), ("B", "A", "old"), _T0 + datetime.timedelta(seconds=8)),
        (datetime.timedelta(seconds=-1), datetime.timedelta(seconds=5), (), ("B", "A", "old"), _T0 - datetime.timedelta(seconds=1)),
        (datetime.timedelta(0), datetime.timedelta(0), (), ("B", "A", "old"), _T0),
        (datetime.timedelta(seconds=1), datetime.timedelta(seconds=5), (Dated(moment=_T0 + datetime.timedelta(seconds=10), value="F"),), ("B", "A", "old"), _T0 + datetime.timedelta(seconds=1)),
    ],
)
def test_history_add_coalesces_strictly_inside_half_open_window_when_future_is_empty(
    delta: datetime.timedelta, interval: datetime.timedelta, future: tuple[Dated[str], ...], expected_values: tuple[str, ...], expected_head_moment: datetime.datetime
) -> None:
    """`History.add` coalesces into `head` iff `future` is empty, `head.value != entry.value`, and `0 <= dt < interval`; exact boundary, negative clock skew, zero interval, and non-empty `future` push instead."""
    start = History(past=(Dated(moment=_T0, value="A"), Dated(moment=_T0 - datetime.timedelta(minutes=1), value="old")), future=future)
    updated = start.add(Dated(moment=_T0 + delta, value="B"), Retention(capacity=10, interval=interval))
    assert updated.future == ()
    assert tuple(entry.value for entry in updated.past) == expected_values
    assert updated.past[0].moment == expected_head_moment


def test_history_add_deduplicates_older_entries_and_enforces_capacity() -> None:
    """Non-coalesced commits drop any older entry carrying the same value, wipe `future`, and truncate `past` to `retention.capacity`."""
    retention = Retention(capacity=3, interval=datetime.timedelta(seconds=5))
    history = History(
        past=(Dated(moment=_T0, value="A"), Dated(moment=_T0 - datetime.timedelta(seconds=10), value="B"), Dated(moment=_T0 - datetime.timedelta(seconds=20), value="C")),
        future=(Dated(moment=_T0 + datetime.timedelta(seconds=30), value="R"),),
    )
    revisited = history.add(Dated(moment=_T0 + datetime.timedelta(seconds=10), value="B"), retention)
    assert revisited.future == ()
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
    """Within capacity, stepping `+k` into `past` and then `-k` back from the arrived state recovers `current.value` and the exact `(past, future)` stacks, while `kept` pushes `current` without shifting `source`."""
    past = tuple(Dated(moment=_T0 - datetime.timedelta(seconds=i + 1), value=value) for i, value in enumerate(past_values))
    future = tuple(Dated(moment=_T0 + datetime.timedelta(seconds=i + 1), value=value) for i, value in enumerate(future_values))
    current = Dated(moment=_T0, value=current_value)
    offset = data.draw(strategies.integers(min_value=1, max_value=len(past)))
    retention = Retention(capacity=len(past) + len(future) + 2)
    history = History(past=past, future=future)

    stepped = history.step(offset, current, retention)
    assert isinstance(stepped, Some)
    target, arrived, kept = stepped.value
    assert target == past[offset - 1].value
    assert kept == History(past=past, future=(current, *future))

    returned = arrived.step(-offset, past[offset - 1], retention)
    assert isinstance(returned, Some)
    back_value, restored, _ = returned.value
    assert (back_value, restored) == (current.value, history)


def test_history_step_rejects_out_of_bounds_and_caps_far_stack() -> None:
    """`step` returns `NOTHING` at zero or beyond either stack, and caps the far stack at `retention.capacity`."""
    entries = tuple(Dated(moment=_T0 - datetime.timedelta(seconds=i), value=f"v{i}") for i in range(4))
    history = History(past=entries[:3], future=(entries[3],))
    current = Dated(moment=_T0 + datetime.timedelta(seconds=1), value="now")

    assert history.step(0, current, Retention(capacity=5)) == NOTHING
    assert history.step(4, current, Retention(capacity=5)) == NOTHING
    assert history.step(-2, current, Retention(capacity=5)) == NOTHING

    stepped = history.step(3, current, Retention(capacity=2))
    assert isinstance(stepped, Some)
    value, arrived, kept = stepped.value
    assert value == "v2"
    assert arrived == History(past=(), future=(entries[1], entries[0]))
    assert kept == History(past=entries[:3], future=(current, entries[3]))


# --- [NAMES]


@pytest.mark.parametrize(
    "name,expected",
    [
        ("", ()),
        ("___---   ///", ()),
        ("simple", ("simple",)),
        ("ALLCAPS", ("ALLCAPS",)),
        ("camelCase", ("camel", "Case")),
        ("PascalCaseWord", ("Pascal", "Case", "Word")),
        ("HDRTone", ("HDR", "Tone")),
        ("XMLHTTPRequest", ("XMLHTTP", "Request")),
        ("RGB2HSV", ("RGB", "2", "HSV")),
        ("v001_render-pass 2.exr", ("v", "001", "render", "pass", "2", "exr")),
        ("12345", ("12345",)),
    ],
)
def test_words_splits_case_changes_acronyms_digits_and_separators(name: str, expected: tuple[str, ...]) -> None:
    """`words` splits identifiers at case transitions, digit runs, and separators while keeping acronym runs intact."""
    assert words(name) == expected


# --- [LENSES]


@given(
    title=strategies.text(min_size=1, max_size=10),
    scores=strategies.lists(strategies.integers(min_value=-1000, max_value=1000), min_size=1, max_size=5),
    replacement=strategies.integers(min_value=-1000, max_value=1000),
    delta_one=strategies.integers(min_value=-50, max_value=50),
    delta_two=strategies.integers(min_value=-50, max_value=50),
    data=strategies.data(),
)
def test_lens_obeys_get_put_put_get_and_put_put_laws(title: str, scores: list[int], replacement: int, delta_one: int, delta_two: int, data: strategies.DataObject) -> None:
    """`focused` and `amended` satisfy get-put (identity), put-get, and put-put (composition) across struct fields (including inherited descriptors) and tuple indices without mutating the original."""
    scene = _Scene(title=title, items=tuple(_DerivedItem(score=score, tag=f"t{i}") for i, score in enumerate(scores)))
    index = data.draw(strategies.integers(min_value=0, max_value=len(scores) - 1))
    lens: Lens = (_Scene.items, index, _BaseItem.score)

    assert focused(int, scene, lens) == Some(scores[index])
    assert amended(int, scene, lens, identity) == Some(scene)

    replaced = amended(int, scene, lens, lambda _: replacement)
    assert replaced.bind(lambda updated: focused(int, updated, lens)) == Some(replacement)
    assert focused(int, scene, lens) == Some(scores[index])

    step_one = amended(int, scene, lens, lambda value: value + delta_one).bind(lambda updated: amended(int, updated, lens, lambda value: value * 2 + delta_two))
    composed = amended(int, scene, lens, lambda value: (value + delta_one) * 2 + delta_two)
    assert step_one == composed


def test_empty_lens_targets_root_and_refuses_wrong_replacement_type() -> None:
    """An empty lens targets the root record itself and rejects a change returning a different type."""
    item = _DerivedItem(score=7, tag="root")
    replacement = _DerivedItem(score=9, tag="next")
    assert focused(_DerivedItem, item, ()) == Some(item)
    assert amended(_DerivedItem, item, (), lambda _: replacement) == Some(replacement)
    assert amended(_DerivedItem, item, (), lambda _: "wrong-type") == NOTHING


@pytest.mark.parametrize(
    "kind,lens",
    [
        (int, (_Scene.items, -1, _BaseItem.score)),
        (int, (_Scene.items, -2, _BaseItem.score)),
        (int, (_Scene.items, 2, _BaseItem.score)),
        (int, (_Scene.items, 0, _OtherStruct.score)),
        (int, (_OtherStruct.score,)),
        (str, (_Scene.items, 0, _BaseItem.score)),
        (int, (_Scene.title, 0)),
        (int, (_Scene.items, "0")),
        (int, (None,)),
    ],
)
def test_lens_returns_nothing_for_negative_or_oob_index_wrong_owner_or_wrong_kind(kind: type[object], lens: Lens) -> None:
    """Negative tuple indices, out-of-bounds indices, mismatched struct descriptors, non-index steps, and wrong leaf kinds all return `NOTHING` without invoking `change`."""
    scene = _Scene(title="main", items=(_DerivedItem(score=1, tag="a"), _DerivedItem(score=2, tag="b")))
    called = False

    def fail(_value: object) -> object:
        nonlocal called
        called = True
        return _value

    assert focused(kind, scene, lens) == NOTHING
    assert amended(kind, scene, lens, fail) == NOTHING
    assert not called
