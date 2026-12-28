"""The shuffled trials of a comparison: pairs of both sides, the same pairs with sides swapped, and controls whose answer is known."""

from collections import Counter
from collections.abc import Iterable, Iterator
from enum import auto, StrEnum
from itertools import combinations, islice

import msgspec
import numpy

from rasm.mahak.comparisons.pictures import Codes
from rasm.mahak.views.frames import differences, Frame
from rasm.mahak.views.matching import shared
from rasm.mahak.views.shots import CROP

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


def trials(matched: Iterable[tuple[Frame, Frame]], real: Iterable[Frame], draw: numpy.random.Generator, /, *, most: int, repeats: bool = True) -> tuple[Pair, ...]:
    """Mixes test pairs, their swaps and controls, without exposing their roles.

    The controls are pairs of `real` pictures, and one reference picture beside its own spoiled copy, on either side
    in turn, so a judge that answers by the side is sure to miss one of them.

    Args:
        matched: Pictures of both sides beside each other, and crops of them.
        real: Pictures of a real reference to show beside each other, none beside a made one.
        draw: Random stream of the study.
        most: Test pairs to show at most.
        repeats: Whether a sample is shown again once every other one was, and controls beside them. An anchor takes neither.

    Returns:
        Pairs in the order a judge sees them. Test pairs show as many different samples as both sides hold before one comes back, each first in a crop at native size where it has one.
    """
    visible = tuple(pair for pair in matched if pair[0].channel is None and pair[0].content != pair[1].content)
    distinct = tuple({pair[0].identity: pair for pair in {pair[1].identity: pair for pair in visible}.values()}.values())
    shuffled = sorted((distinct[at] for at in draw.permutation(len(distinct))), key=lambda pair: not pair[0].crop or min(frame.resolution or 0 for frame in pair) < CROP)
    ranks = tuple(map(max, _repeats(own.sample for own, _ in shuffled), _repeats(other.sample for _, other in shuffled)))
    chosen = tuple(pair for rank, pair in sorted(zip(ranks, shuffled, strict=True), key=lambda row: row[0]) if repeats or not rank)[:most]

    tests = tuple((Role.TEST, own.file, other.file, bool(draw.integers(2)), at) for at, (own, other) in enumerate(chosen))
    swaps = tuple((Role.SWAPPED, own, other, not turned, at) for _, own, other, turned, at in tests)
    originals = tuple(frame for frame in real if frame.channel is None)
    alike = ((first, second) for first, second in combinations([originals[at] for at in draw.permutation(len(originals))], 2) if _level(first, second))
    controls = (
        *((Role.REFERENCE, first.file, second.file, bool(draw.integers(2)), -1) for first, second in islice(alike, 2)),
        *((Role.DEGRADED, other.file, other.file, turned, -1) for _, other in chosen[:1] if repeats for turned in (False, True)),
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
    """Counts pairs whose samples no earlier one of them has shown.

    On a real side a sample is one piece, however many photographs and crops show it. On a made side it is one place
    of the surface, as a design is a population of places.

    Returns:
        The number of such pairs, which is what a count of them proves.
    """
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
    """Whether two pictures already show the same meters at the same size in one view and light."""
    alike = (first.view, first.light, first.setting) == (second.view, second.light, second.setting) and not differences(first, second)
    pair = shared(first, second) if alike else None
    return pair is not None and all((cut.columns, cut.rows) == (frame.columns, frame.rows) for cut, frame in zip(pair, (first, second), strict=True))
