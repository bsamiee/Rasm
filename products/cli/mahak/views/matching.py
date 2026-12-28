"""What stands beside what: the pictures of two sides taken in the same conditions, cut to the meters, the pixels and the moments both hold."""

from collections.abc import Callable, Hashable, Iterable, Iterator
from itertools import chain, starmap
import math
from typing import Final

import msgspec
import numpy

from rasm.mahak.views.frames import differences, Frame, Side
from rasm.mahak.views.shots import CROP, Form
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
    says, and a picture without a view stands beside any still or clip that has no partner of its own name.

    Returns:
        Matching, with both pictures of a pair cut to what they share.
    """
    sides = grouped((frame.side, frame) for frame in frames)
    made, real = (tracks(sides.get(side, ())) for side in Side)
    partners = tuple(
        _partnered(
            made,
            real,
            (
                (lambda frame: frame.track, lambda _own, _other: True),
                (lambda frame: msgspec.structs.replace(frame, light=None).track, lambda own, other: None in {own.light, other.light}),
                (lambda frame: (frame.moving, frame.channel), lambda own, other: None in {own.view, other.view}),
            ),
        )
    )
    held = {track[0] for pair in partners for track in pair}
    met = tuple((own[0], other[0], differences(own[0], other[0]) or (() if shared(own[0], other[0]) else ("scale",))) for own, other in partners)
    return Matching(
        pairs=tuple(
            cut
            for (own, other), (_, _, apart) in zip(partners, met, strict=True)
            if not apart
            for pair in (timed(own, other) if own[0].moving else ((own[0], other[0]),))
            if pair[0].source != pair[1].source or not pair[0].source
            for cut in (shared(*pair),)
            if cut is not None
        ),
        apart=tuple(row for row in met if row[2]),
        alone=tuple(track[0] for track in (*made, *real) if track[0] not in held),
    )


def _partnered(
    made: tuple[tuple[Frame, ...], ...], real: tuple[tuple[Frame, ...], ...], rules: tuple[tuple[Callable[[Frame], Hashable], Callable[[Frame, Frame], bool]], ...], /
) -> Iterator[tuple[tuple[Frame, ...], tuple[Frame, ...]]]:
    """Pairs stills and clips by each rule in turn, those no earlier rule paired in the order they come."""
    match rules:
        case ((name, open_), *rest):
            others = grouped((name(track[0]), track) for track in real)
            found = tuple(
                (own, other) for key, owns in grouped((name(track[0]), track) for track in made).items() for own, other in zip(owns, others.get(key, ()), strict=False) if open_(own[0], other[0])
            )
            taken = {track[0] for pair in found for track in pair}
            left, right = (tuple(track for track in side if track[0] not in taken) for side in (made, real))
            yield from found
            yield from _partnered(left, right, tuple(rest))
        case _:
            return


# --- [MOMENTS]


def tracks(frames: Iterable[Frame], /) -> tuple[tuple[Frame, ...], ...]:
    """Gathers some frames into stills and clips, the pictures of a clip in the order they are shown."""
    return tuple(tuple(sorted(track, key=lambda frame: (frame.time or 0.0, frame.index or 0))) for track in grouped((frame.track, frame) for frame in frames).values())


def watched[T](pictures: tuple[T, ...], /) -> tuple[T, ...]:
    """Keeps the pictures of a clip a judge looks at: runs of adjacent ones from its start to its end, with one between every two."""
    if len(pictures) < RUNS * (RUN + 1):
        return pictures
    starts = (round(float(at)) for at in numpy.linspace(0, len(pictures) - RUN, 2 * RUNS - 1))
    chosen = {start + step for nth, start in enumerate(starts) for step in range(1 if nth % 2 else RUN)}
    return tuple(pictures[at] for at in sorted(chosen))


def timed(own: tuple[Frame, ...], other: tuple[Frame, ...], /) -> Iterator[tuple[Frame, Frame]]:
    """Finds the picture of a made clip at each moment of a recorded one that is looked at, both at the cadence of the slower and as long as the shorter."""
    slower: float | None
    match own[0], other[0]:
        case Frame(rate=float(made), time=float()), Frame(rate=float(real), time=float()):
            slower, step = min(made, real), max(1, round(real / made))
        case _:
            slower, step = None, 1

    def moment(frame: Frame, /) -> float:
        return frame.time * slower if slower is not None and frame.time is not None else float(frame.index or 0)

    for frame in watched(tuple(frame for frame in other[::step] if moment(frame) <= moment(own[-1]) + 0.5)):
        near = min(own, key=lambda held: abs(moment(held) - moment(frame)))
        if abs(moment(near) - moment(frame)) <= 0.5:
            yield msgspec.structs.replace(near, rate=near.rate if slower is None else slower), frame


# --- [CROPS]


def shared(first: Frame, second: Frame, /) -> tuple[Frame, Frame] | None:
    """Cuts two pictures to the meters both hold, at the pixel pitch of the coarser.

    Returns:
        Both pictures at one scale and size, or as wholes of one shape and no width where either states none. None where a slanted camera or an object leaves nothing to crop.
    """
    scaled = first.width is not None and second.width is not None
    pair = tuple(frame if scaled else msgspec.structs.replace(frame, width=None) for frame in (first, second))
    extents = tuple((width, width * frame.rows / frame.columns) for frame in pair for width in (frame.width or 1.0,))
    wide, high = (min(lengths) for lengths in zip(*extents, strict=True))
    regions = tuple((frame.columns * wide / across, frame.rows * high / tall) for frame, (across, tall) in zip(pair, extents, strict=True))
    columns = max(1, math.floor(min(region[0] for region in regions) + 1e-6))
    rows = max(1, round(columns * high / wide))
    fixed = scaled and any(frame.form is Form.OBJECT or frame.slanted for frame in pair)

    def cut(frame: Frame, region: tuple[float, float], /) -> Frame:
        exact = abs(region[0] / columns - 1.0) < 0.005 and frame.columns >= columns and frame.rows >= rows
        width, height = (float(columns), float(rows)) if exact else region
        x, y = (0.5 * (frame.columns - width), 0.5 * (frame.rows - height))
        corner = (float(math.floor(x)), float(math.floor(y))) if exact else (x, y)
        return frame if (width, height) == (frame.columns, frame.rows) == (columns, rows) else frame.cut((*corner, width, height), (columns, rows))

    match fixed:
        case True if not all(math.isclose(*lengths, rel_tol=0.02) for lengths in zip(*extents, strict=True)):
            return None
        case _:
            own, other = starmap(cut, zip(pair, regions, strict=True))
            return own, other


def crops(width: int, height: int, count: int, seed: int, /, *, size: int = CROP) -> Iterator[tuple[int, int, int]]:
    """Samples disjoint squares of a size or the largest that fit, by their left, top and side."""
    grids = ((columns, math.ceil(count / columns)) for columns in range(1, count + 1))
    columns, rows = max(grids, key=lambda grid: min(width // grid[0], height // grid[1]))
    wide, high = width // columns, height // rows
    side = min(wide, high, size)
    draw = numpy.random.default_rng([seed, size])
    cells = draw.permutation(columns * rows)[:count]
    offsets = draw.integers((wide - side + 1, high - side + 1), size=(count, 2))
    return ((int(index % columns * wide + x), int(index // columns * high + y), side) for index, (x, y) in zip(cells, offsets, strict=True) if side > 0)


def details(columns: int, rows: int, count: int, seed: int, /) -> tuple[tuple[int, int, int], ...]:
    """Squares of a picture a judge sees reduced: some at its own pixels, and in one more than ten times as wide two halfway between them and the whole."""
    halfway = crops(columns, rows, 2, seed, size=math.isqrt(min(columns, rows) * CROP)) if min(columns, rows) > 10 * CROP else ()
    return tuple(chain(halfway, crops(columns, rows, min(count, columns // CROP * (rows // CROP)), seed) if min(columns, rows) >= CROP else ()))
