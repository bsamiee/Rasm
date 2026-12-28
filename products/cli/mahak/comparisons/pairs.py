"""The shuffled trials of a comparison: pairs of both sides, the same pairs with sides swapped, two real ones and a degraded one."""

from collections import Counter
from collections.abc import Iterable, Iterator
from enum import auto, StrEnum
from itertools import combinations, islice

import msgspec
import numpy

from rasm.mahak.comparisons.pictures import Codes
from rasm.mahak.rubric.attributes import TRIALS
from rasm.mahak.views.frames import differences, Frame
from rasm.mahak.views.shots import CROP
from rasm.mahak.views.windows import shared

# --- [TYPES] ----------------------------------------------------------------------------


class Position(StrEnum):
    """An anonymous side of a pair."""

    LEFT = auto()
    RIGHT = auto()


class Role(StrEnum):
    """The purpose a pair is shown for."""

    TEST = auto()
    SWAPPED = auto()
    REFERENCE = auto()
    DEGRADED = auto()


class Pair(msgspec.Struct, frozen=True, kw_only=True):
    """The private attribution of an anonymous trial, `file` the name a judge knows it by: the pictures at both positions, the position of the made one and the trial it swaps."""

    file: str
    role: Role
    left: str
    right: str
    made: Position | None
    twin: str = ""


# --- [OPERATIONS] -----------------------------------------------------------------------


def trials(matched: Iterable[tuple[Frame, Frame]], draw: numpy.random.Generator, /, *, real: bool) -> tuple[Pair, ...]:
    """Mixes test pairs, their swaps and, where the reference is `real`, its controls, without exposing their roles.

    Returns:
        Pairs in the order a judge sees them. Test pairs show as many different samples as both sides hold before one comes back, crops at native size first.
    """
    visible = tuple(pair for pair in matched if pair[0].channel is None and pair[0].content != pair[1].content)
    crops = tuple(pair for pair in visible if pair[0].crop)
    native = tuple(pair for pair in crops if all((frame.resolution or 0) >= CROP for frame in pair))
    distinct = {pair[0].identity: pair for pair in {pair[1].identity: pair for pair in native or crops or visible}.values()}
    shuffled = tuple(tuple(distinct.values())[at] for at in draw.permutation(len(distinct)))
    ranks = tuple(map(max, _repeats(own.sample for own, _ in shuffled), _repeats(other.sample for _, other in shuffled)))
    chosen = tuple(pair for _, pair in sorted(zip(ranks, shuffled, strict=True), key=lambda row: (row[0], row[1][0].view is not None)))[:TRIALS]

    tests = tuple((Role.TEST, own.file, other.file, bool(draw.integers(2)), at) for at, (own, other) in enumerate(chosen))
    swaps = tuple((Role.SWAPPED, own, other, not turned, at) for _, own, other, turned, at in tests)
    originals = tuple(other for _, other in shuffled if real)
    alike = ((first, second) for first, second in combinations(originals, 2) if (first.view, first.light, first.setting) == (second.view, second.light, second.setting) and _level(first, second))
    controls = (
        *((Role.REFERENCE, first.file, second.file, bool(draw.integers(2)), -1) for first, second in islice(alike, 2)),
        *((Role.DEGRADED, frame.file, frame.file, bool(draw.integers(2)), -1) for frame in originals[:1]),
    )
    rows = (*tests, *swaps, *controls)
    order = tuple(rows[at] for at in draw.permutation(len(rows)))
    names = {at: f"pair-{nth:02}.png" for nth, (role, _, _, _, at) in enumerate(order, 1) if role is Role.TEST}
    return tuple(
        Pair(
            file=f"pair-{nth:02}.png",
            role=role,
            left=other if turned else own,
            right=own if turned else other,
            made=None if role is Role.REFERENCE else Position.RIGHT if turned else Position.LEFT,
            twin=names[at] if role is Role.SWAPPED else "",
        )
        for nth, (role, own, other, turned, at) in enumerate(order, 1)
    )


def independent(pairs: Iterable[tuple[Frame, Frame]], /) -> int:
    """Counts pairs whose samples no earlier one of them has shown. Two crops of one photograph prove no more than one."""
    seen: tuple[frozenset[str], frozenset[str], int] = frozenset(), frozenset(), 0
    for own, other in pairs:
        made, real, count = seen
        seen = seen if own.sample in made or other.sample in real else (made | {own.sample}, real | {other.sample}, count + 1)
    return seen[2]


def degraded(codes: Codes, /) -> Codes:
    """Quantizes coarsely and samples every sixth pixel, a loss any judge who looks can see."""
    block = codes[::6, ::6] // 32 * 32 + 16
    return numpy.asarray(numpy.repeat(numpy.repeat(block, 6, 0), 6, 1)[: codes.shape[0], : codes.shape[1]], dtype=numpy.uint8)


def _repeats(samples: Iterable[str], /) -> Iterator[int]:
    """How often each sample has come before."""
    held = Counter[str]()
    for sample in samples:
        yield held[sample]
        held[sample] += 1


def _level(first: Frame, second: Frame, /) -> bool:
    """Whether two pictures already show the same meters at the same size."""
    pair = None if differences(first, second) else shared(first, second)
    return pair is not None and all((cut.columns, cut.rows) == (frame.columns, frame.rows) for cut, frame in zip(pair, (first, second), strict=True))
