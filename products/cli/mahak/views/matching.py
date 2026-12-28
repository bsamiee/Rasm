"""What stands beside what: pictures of two sides, cut to the meters, pixels and moments both hold."""

from collections.abc import Iterable, Iterator, Mapping
import copy
from functools import reduce
from itertools import chain
import math
from typing import Final, Self

import msgspec
import numpy

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Factor, Frame, Side, spanned, taken_in
from rasm.mahak.views.shots import CROP
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

RUN: Final = 5
RUNS: Final = 3

# --- [TYPES] ----------------------------------------------------------------------------


class Matching(msgspec.Struct, frozen=True, kw_only=True):
    """The pictures of two sides that stand beside each other, those kept apart by what differs, and the first of each still or clip of the reference alone."""

    pairs: tuple[tuple[Frame, Frame], ...] = ()
    apart: tuple[tuple[Frame, Frame, tuple[str, ...]], ...] = ()
    alone: tuple[Frame, ...] = ()

    @classmethod
    def of(cls, frames: Iterable[Frame], called: Mapping[str, str] = {}, /) -> Self:
        """Pairs what both sides show, cut to what they share. Those of one view, light, map and setting stand together, and one without a light or a view beside any: first those that share most, then files of one name in `called`, then one place, then the most alike."""
        sides = grouped((frame.side, frame) for frame in frames)
        made, real = (tracks(sides.get(side, ())) for side in Side)

        def paired(held: Mapping[int, int], row: tuple[int, ...], /) -> Mapping[int, int]:
            *_, own, other = row
            return held if own in held or other in held.values() else {**held, own: other}

        def unlike(own: Frame, other: Frame, /) -> Iterator[tuple[int, ...]]:
            view, light, channel, setting, place, moving, crop = (first != second for first, second in zip(own.track, other.track, strict=True))
            anywhere, lit = None in {own.view, other.view}, light and "" not in {own.light, other.light}
            if not (channel or moving or (not anywhere and (view or setting or place or crop or lit))):
                yield view + light + setting + crop, called.get(own.source) != called.get(other.source), place, len(own.differences(other))

        def timed(own: tuple[Frame, ...], other: tuple[Frame, ...], /) -> Iterator[tuple[Frame, Frame]]:
            """Finds the made picture at each moment looked at, by number for stills and where a side states no cadence. Both take the gray of a real one without color."""
            first, second, colored = own[0], other[0], any(frame.gray is None for frame in other)
            numbered = not first.moving or Factor.CADENCE in first.unknown | second.unknown
            slower, step = (first.rate, 1) if numbered else (min(first.rate, second.rate), max(1, round(second.rate / first.rate)))

            def moment(frame: Frame, /) -> float:
                return float(frame.index) if numbered else frame.time * slower

            for frame in watched(tuple(frame for frame in other[::step] if moment(frame) <= moment(own[-1]) + 0.5)):
                near = min(own, key=lambda held: abs(moment(held) - moment(frame)))
                if abs(moment(near) - moment(frame)) <= 0.5:
                    gray = None if colored else frame.gray
                    yield copy.replace(near, rate=slower, gray=gray), copy.replace(frame, gray=gray)

        ranked = sorted((*apart, at, nth) for at, own in enumerate(made) for nth, other in enumerate(real) for apart in unlike(own[0], other[0]))
        partners = reduce(paired, ranked, dict[int, int]())
        met = tuple((made[own], real[other], made[own][0].differences(real[other][0])) for own, other in partners.items())
        beside = (pair for own, other, apart in met if not apart for pair in timed(own, other))
        return cls(
            pairs=tuple(shared(own, other) for own, other in beside if (own.source != other.source or not own.source) and not own.differences(other)),
            apart=tuple((own[0], other[0], apart) for own, other, apart in met if apart),
            alone=tuple(track[0] for at, track in enumerate(real) if at not in partners.values()),
        )


class Coverage(msgspec.Struct, frozen=True, kw_only=True):
    """What a study can settle, what it lacks for the rest, and the widths, finest pixel and lights of the claim."""

    settled: frozenset[Attribute] = frozenset()
    lacking: tuple[str, ...] = ()
    scope: str = ""

    @classmethod
    def of(cls, medium: Medium, matching: Matching, called: Mapping[str, str] = {}, /, *, thickness: float | None = None) -> Self:
        """Reads what matched pictures settle, planned or finished, `called` naming the file of each source."""

        def titled(frame: Frame, /) -> str:
            return "/".join(frame.names) or ("the clip" if frame.moving else called.get(frame.source, "a picture"))

        def few(names: Iterable[str], /) -> str:
            held = tuple(dict.fromkeys(names))
            return listed(held) if len(held) < 4 else f"{len(held)} pictures"

        def asked(attributes: frozenset[Attribute], /) -> Iterator[str]:
            """Names the fewest pictures that show some attributes."""
            taken = ((view, held) for view in medium.views for held in taken_in(view, opaque=thickness is None) if held.channel is None)
            view, best = max(taken, key=lambda row: (len(attributes.intersection(row[0].attributes)), len(row[0].attributes)))
            if gained := attributes.intersection(view.attributes):
                across = f", {view.shot.across:g} m across" if view.shot.across else ""
                yield f"nothing shows {worded(gained)}, which one {'clip' if view.shot.rate else 'picture'} of each side in {'/'.join(best.names)}{across} would"
                yield from asked(attributes - gained)

        whole = tuple(pair for pair in matching.pairs if not pair[0].crop)
        seen = tuple((own, tuple((frame, said, holds) for frame, beside in ((own, other), (other, own)) for said, holds in frame.doubts(medium, beside))) for own, other in whole)
        settled = frozenset[Attribute]().union(*(own.attributes.difference(*(holds for *_, holds in doubts)) for own, doubts in seen))
        left = grouped(((said, frozenset(holds) - settled), frame) for own, doubts in seen for frame, said, holds in doubts if own.attributes.intersection(holds) - settled)
        lone = grouped((", which states no width to draw it by" if medium.scaled and Factor.WIDTH in frame.unknown else "", titled(frame)) for frame in matching.alone)
        shown = frozenset[Attribute]().union(*(frame.attributes for frame in (*(own for own, _ in whole), *(own for own, _, _ in matching.apart), *matching.alone)))
        faded = grouped((Attribute.COLOR, titled(other)) for _, other in whole if other.gray and Attribute.COLOR not in settled)
        known = tuple(own.beside(other) for own, other in whole)
        sized = tuple(frame for frame in known if Factor.WIDTH not in frame.unsure)
        finest = sorted(filter(None, (frame.pitch for frame in sized)))[:1]
        lights = listed(frame.light for frame in known if Factor.LIGHT not in frame.unsure)
        return cls(
            settled=settled,
            lacking=(
                *(f"both sides differ in {listed(causes)}, in {names}" for names, causes in dict.fromkeys((titled(own), causes) for own, _, causes in matching.apart)),
                *(f"{Side.CANDIDATE} shows nothing beside {few(names)} of the {Side.REFERENCE}{unscaled}" for unscaled, names in lone.items()),
                *(f"{listed(sorted(frame.side for frame in held))}: {said}, in {few(map(titled, held))}, which leaves {worded(kept)} open" for (said, kept), held in left.items()),
                *(f"no color to judge beside {few(names)} of the {Side.REFERENCE}, so both sides are shown in black and white" for names in faded.values()),
                *asked(frozenset(Attribute) - shown),
            ),
            scope=", ".join(filter(None, (spanned(sized), *(f"down to {1000.0 * pitch:.2g} mm a pixel" for pitch in finest), lights and f"in {lights}"))),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def tracks(frames: Iterable[Frame], /) -> tuple[tuple[Frame, ...], ...]:
    """Gathers frames into stills and clips in the order of their moments. Lamps turn and widths close as the view moves, unless the pictures already differ in them."""

    def moved(track: tuple[Frame, ...], /) -> tuple[Frame, ...]:
        shot, start, lasts = track[0].shot, track[0].time, track[-1].time - track[0].time
        if not lasts or (shot.turn, shot.closes) == (0.0, 1.0) or len({(frame.rig, frame.width) for frame in track}) > 1:
            return track
        shares = ((frame, (frame.time - start) / lasts) for frame in track)
        return tuple(copy.replace(frame, rig=frame.rig.turned(math.radians(shot.turn * share)), width=frame.width * shot.closes**share) for frame, share in shares)

    return tuple(moved(tuple(sorted(track, key=lambda frame: (frame.time, frame.index)))) for track in grouped((frame.track, frame) for frame in frames).values())


def watched[T](pictures: tuple[T, ...], /) -> tuple[T, ...]:
    """Keeps what a judge looks at of a clip: runs of adjacent pictures, and one between every two runs."""
    if len(pictures) < RUNS * (RUN + 1):
        return pictures
    starts = (round(float(at)) for at in numpy.linspace(0, len(pictures) - RUN, 2 * RUNS - 1))
    return tuple(pictures[at] for at in sorted({start + step for nth, start in enumerate(starts) for step in range(1 if nth % 2 else RUN)}))


def shared(first: Frame, second: Frame, /) -> tuple[Frame, Frame]:
    """Cuts two pictures to the meters both hold, at the pitch of the coarser and below the row where a slanted camera sees past its reach, or to one shape where either states no width."""
    unscaled = Factor.WIDTH in first.unknown | second.unknown
    own, other = (copy.replace(frame, width=1.0, unknown=frame.unknown | {Factor.WIDTH}) if unscaled else frame for frame in (first, second))
    wide, high = (min(spans) for spans in zip(own.extent, other.extent, strict=True))
    columns = max(1, math.floor(wide * min(frame.columns / frame.width for frame in (own, other)) + 1e-6))
    rows = max(1, round(columns * high / wide))

    def cut(frame: Frame, /) -> Frame:
        """Keeps pixels as they lie where the scales agree, and else averages them."""
        density = frame.columns / frame.width
        exact = abs(wide * density / columns - 1.0) < 0.005 and frame.columns >= columns and frame.rows >= rows
        width, height = (columns, rows) if exact else (min(wide * density, frame.columns), min(high * density, frame.rows))
        x, y = (frame.columns - width) / 2.0, (frame.rows - height) / 2.0
        corner = (x // 1.0, y // 1.0) if exact else (x, y)
        return frame if (width, height) == (frame.columns, frame.rows) == (columns, rows) else frame.cut((*corner, width, height), (columns, rows))

    first, second = cut(own), cut(other)
    top = min(rows - 1, max(math.ceil(rows * frame.beyond / frame.rows) for frame in (own, other)))
    seen = (0, top, columns, rows - top), (columns, rows - top)
    return (first.cut(*seen), second.cut(*seen)) if top else (first, second)


def crops(width: int, height: int, count: int, seed: int, /, *, size: int = CROP) -> Iterator[tuple[int, int, int]]:
    """Samples disjoint squares of a size, or the largest that fit, by left, top and side."""
    columns, rows = max(((across, math.ceil(count / across)) for across in range(1, count + 1)), key=lambda grid: min(width // grid[0], height // grid[1]))
    wide, high = width // columns, height // rows
    side = min(wide, high, size)
    draw = numpy.random.default_rng([seed, size])
    cells = draw.permutation(columns * rows)[:count]
    offsets = draw.integers((wide - side + 1, high - side + 1), size=(count, 2))
    return ((int(index % columns * wide + x), int(index // columns * high + y), side) for index, (x, y) in zip(cells, offsets, strict=True) if side > 0)


def cut_alike[P: tuple[Frame, ...]](view: P, seed: int, /, *asked: tuple[int, int]) -> Iterator[P]:
    """Cuts every picture of a view at the same squares, as many of each size as asked for, numbered from 1."""
    squares = chain.from_iterable(crops(view[0].columns, view[0].rows, count, seed, size=size) for count, size in asked)
    return (type(view)(frame.cut((x, y, size, size), (min(size, CROP), min(size, CROP)), crop=nth) for frame in view) for nth, (x, y, size) in enumerate(squares, 1))


def worded(attributes: Iterable[Attribute], /) -> str:
    """Names attributes in the order of the rubric."""
    return listed(attribute.label.casefold() for attribute in sorted(attributes, key=tuple(Attribute).index))


def listed(names: Iterable[str], /) -> str:
    """Joins names as a sentence does, each once."""
    *most, last = tuple(dict.fromkeys(names)) or ("",)
    return " and ".join(filter(None, (", ".join(most), last)))
