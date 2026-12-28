"""What stands beside what: the pictures of two sides taken in the same conditions, cut to the meters, the pixels and the moments both hold."""

from collections.abc import Iterable, Iterator, Mapping
import copy
from functools import reduce
from itertools import chain
import math
from typing import Final

import msgspec
import numpy

from rasm.mahak.views.frames import differences, Frame, Side
from rasm.mahak.views.shots import CROP
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

RUN: Final = 5
RUNS: Final = 3

# --- [TYPES] ----------------------------------------------------------------------------


class Matching(msgspec.Struct, frozen=True, kw_only=True):
    """The pictures of two sides that stand beside each other, those that would but for what differs, and the first of every still or clip that stands alone."""

    pairs: tuple[tuple[Frame, Frame], ...] = ()
    apart: tuple[tuple[Frame, Frame, tuple[str, ...]], ...] = ()
    alone: tuple[Frame, ...] = ()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SIDES]


def matched(frames: Iterable[Frame], /) -> Matching:
    """Pairs what both sides show, the reference deciding which moments of a clip are looked at.

    Pictures of one name stand together. Where one side names no light it stands beside the other whatever that one
    says, and a picture without a view beside any still or clip. Those with most names in common are paired first, then
    those that agree in most of their conditions, then in the order they come.

    Returns:
        Matching, with both pictures of a pair cut to what they share.
    """
    sides = grouped((frame.side, frame) for frame in frames)
    made, real = (tracks(sides.get(side, ())) for side in Side)

    def paired(held: Mapping[int, int], row: tuple[int, int, int, int], /) -> Mapping[int, int]:
        *_, own, other = row
        return held if own in held or other in held.values() else {**held, own: other}

    ranked = sorted((unlike, len(differences(own[0], other[0])), at, nth) for at, own in enumerate(made) for nth, other in enumerate(real) for unlike in _unlike(own[0], other[0]))
    partners = reduce(paired, ranked, dict[int, int]())
    met = tuple((made[own], real[other], differences(made[own][0], real[other][0])) for own, other in partners.items())
    return Matching(
        pairs=tuple(
            shared(*pair)
            for own, other, apart in met
            if not apart
            for pair in (timed(own, other) if own[0].moving else ((own[0], other[0]),))
            if (pair[0].source != pair[1].source or not pair[0].source) and not differences(*pair)
        ),
        apart=tuple((own[0], other[0], apart) for own, other, apart in met if apart),
        alone=(*(track[0] for at, track in enumerate(made) if at not in partners), *(track[0] for at, track in enumerate(real) if at not in partners.values())),
    )


def _unlike(own: Frame, other: Frame, /) -> Iterator[int]:
    """Counts the names two pictures do not share, where they can stand beside each other."""
    view, light, channel, setting, place, moving, crop = (first != second for first, second in zip(own.track, other.track, strict=True))
    if not (channel or moving) and (None in {own.view, other.view} or not (view or setting or place or crop or (light and None not in {own.light, other.light}))):
        yield view + light + setting + place + crop


# --- [MOMENTS]


def tracks(frames: Iterable[Frame], /) -> tuple[tuple[Frame, ...], ...]:
    """Gathers some frames into stills and clips, the pictures of a clip in the order they are shown."""
    return tuple(tuple(sorted(track, key=lambda frame: (frame.time or 0.0, frame.index or 0))) for track in grouped((frame.track, frame) for frame in frames).values())


def watched[T](pictures: tuple[T, ...], /) -> tuple[T, ...]:
    """Keeps the pictures of a clip a judge looks at: runs of adjacent ones from its start to its end, with one between every two."""
    if len(pictures) < RUNS * (RUN + 1):
        return pictures
    starts = (round(float(at)) for at in numpy.linspace(0, len(pictures) - RUN, 2 * RUNS - 1))
    return tuple(pictures[at] for at in sorted({start + step for nth, start in enumerate(starts) for step in range(1 if nth % 2 else RUN)}))


def timed(own: tuple[Frame, ...], other: tuple[Frame, ...], /) -> Iterator[tuple[Frame, Frame]]:
    """Finds the picture of a made clip at each moment of a recorded one that is looked at, both at the cadence of the slower and as long as the shorter."""
    rates = tuple(track[0].rate for track in (own, other) if track[0].time is not None and track[0].rate is not None)
    slower, step = (min(rates), round(rates[1] / min(rates))) if len(rates) == len(Side) else (None, 1)

    def moment(frame: Frame, /) -> float:
        return frame.time * slower if slower is not None and frame.time is not None else float(frame.index or 0)

    for frame in watched(tuple(frame for frame in other[::step] if moment(frame) <= moment(own[-1]) + 0.5)):
        near = min(own, key=lambda held: abs(moment(held) - moment(frame)))
        if abs(moment(near) - moment(frame)) <= 0.5:
            yield copy.replace(near, rate=slower or near.rate), frame


# --- [CROPS]


def shared(first: Frame, second: Frame, /) -> tuple[Frame, Frame]:
    """Cuts two pictures to the meters both hold, at the pixel pitch of the coarser.

    Returns:
        Both pictures at one scale and size, or as wholes of one shape and no width where either states none.
    """
    whole = first.width is None or second.width is None
    own, other = (copy.replace(frame, width=None) if whole else frame for frame in (first, second))
    pitches = tuple((frame.width or 1.0) / frame.columns for frame in (own, other))
    wide, high = (min(count * pitch for count, pitch in zip(counts, pitches, strict=True)) for counts in ((own.columns, other.columns), (own.rows, other.rows)))
    columns = max(1, math.floor(wide / max(pitches) + 1e-6))
    rows = max(1, round(columns * high / wide))

    def cut(frame: Frame, pitch: float, /) -> Frame:
        exact = abs(wide / pitch / columns - 1.0) < 0.005 and frame.columns >= columns and frame.rows >= rows
        width, height = (columns, rows) if exact else (min(wide / pitch, frame.columns), min(high / pitch, frame.rows))
        x, y = ((count - size) / 2.0 for count, size in ((frame.columns, width), (frame.rows, height)))
        corner = (x // 1.0, y // 1.0) if exact else (x, y)
        return frame if (width, height) == (frame.columns, frame.rows) == (columns, rows) else frame.cut((*corner, width, height), (columns, rows))

    return cut(own, pitches[0]), cut(other, pitches[1])


def crops(width: int, height: int, count: int, seed: int, /, *, size: int = CROP) -> Iterator[tuple[int, int, int]]:
    """Samples disjoint squares of a size or the largest that fit, by their left, top and side."""
    columns, rows = max(((across, math.ceil(count / across)) for across in range(1, count + 1)), key=lambda grid: min(width // grid[0], height // grid[1]))
    wide, high = width // columns, height // rows
    side = min(wide, high, size)
    draw = numpy.random.default_rng([seed, size])
    cells = draw.permutation(columns * rows)[:count]
    offsets = draw.integers((wide - side + 1, high - side + 1), size=(count, 2))
    return ((int(index % columns * wide + x), int(index // columns * high + y), side) for index, (x, y) in zip(cells, offsets, strict=True) if side > 0)


def cut_alike[P: tuple[Frame, ...]](view: P, squares: Iterable[tuple[int, int, int]], /) -> Iterator[P]:
    """Cuts every picture of a view at the same squares, numbered from 1 and shown no larger than a judge sees at full size."""
    return (type(view)(frame.cut((x, y, size, size), (min(size, CROP), min(size, CROP)), crop=nth) for frame in view) for nth, (x, y, size) in enumerate(squares, 1))


def details(columns: int, rows: int, count: int, seed: int, /) -> tuple[tuple[int, int, int], ...]:
    """Squares of a picture a judge sees reduced: some at its own pixels, and in one more than ten times as wide two halfway between them and the whole."""
    halfway = crops(columns, rows, 2, seed, size=math.isqrt(min(columns, rows) * CROP)) if min(columns, rows) > 10 * CROP else ()
    return tuple(chain(halfway, crops(columns, rows, min(count, columns // CROP * (rows // CROP)), seed) if min(columns, rows) >= CROP else ()))
