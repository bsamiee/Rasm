"""The parts of a surface that frames are drawn from."""

from collections.abc import Iterable, Iterator, Mapping
import copy
from itertools import chain, cycle
import math
from typing import Final

import msgspec
import numpy

from rasm.mahak.rubric.attributes import CONTESTS
from rasm.mahak.views.frames import Conditions, Factor, Frame, requested, Side, STANDARD, taken_in
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import crops, tracks, watched
from rasm.mahak.views.shots import SPAN, View
from rasm.records.iterables import grouped, reachable

# --- [VALUES] ---------------------------------------------------------------------------

_FIELDS: Final[Mapping[View | None, tuple[float, float]]] = {
    view: (sum(other.shot.across for other in View if (other.shot.across, other) < (view.shot.across, view)), view.shot.across) for view in View if view.shot.across
}
"""Meters the narrower views span together, and those of each view."""

# --- [TYPES] ----------------------------------------------------------------------------


class Window(msgspec.Struct, frozen=True, kw_only=True):
    """A rectangle of a surface: the meters of a texel, its columns and rows, its corner in the material, the meters right and down of that where its cameras look, and the frames drawn of it."""

    pitch: float
    texels: tuple[int, int]
    origin: tuple[float, float]
    target: tuple[float, float]
    frames: tuple[Frame, ...]

    @property
    def across(self) -> tuple[float, float]:
        """Meters its columns and its rows span."""
        return self.pitch * self.texels[0], self.pitch * self.texels[1]

    def meets(self, other: "Window", /) -> bool:
        """Whether some of the surface lies in both."""
        spans = zip(self.origin, self.across, other.origin, other.across, strict=True)
        return all(max(own, opposite) + 0.5 * min(self.pitch, other.pitch) < min(own + span, opposite + reach) for own, span, opposite, reach in spans)


# --- [OPERATIONS] -----------------------------------------------------------------------


def planned(
    side: Side,
    views: tuple[View, ...],
    seed: int,
    /,
    *,
    lights: tuple[Conditions, ...] = STANDARD,
    bounds: tuple[float, float] | None = None,
    texel: float = 0.0,
    thickness: float | None = None,
    pixels: int | None = None,
    opposite: tuple[Frame, ...] = (),
    piece: tuple[int, int] = (0, 1),
) -> tuple[Window, ...]:
    """Plans what a drawing shows: every picture opposite as it was taken, else what a medium is judged in, and crops beside another drawing.

    `bounds` are the meters the surface spans, None without an end, and `texel` those of a texel, 0 for one drawing alone.
    `piece` is the number of the thing, from 0, and how many share the places, the first one beside the first real piece. A
    picture of unknown light is taken in the first of its view among the `lights`.

    Returns:
        Windows of each view, without pictures of unknown width and views the surface is far too small for.
    """
    (at, pieces), named, places = piece, {held.light: held for held in lights}, sorted({frame.place for frame in opposite})

    def lit(frame: Frame, /) -> Frame:
        first = next(named[light] for light in (*frame.shot.lights, *named) if light in named)
        return frame.under(first.lighting) if {Factor.LIGHT, Factor.LAMPS} <= frame.unknown else frame

    def followed(frame: Frame, /) -> Frame:
        """Draws a picture as it was taken, which decides all but what stays `unknown`."""
        reduced = min(1.0, (pixels or 8192) / max(frame.size))
        columns, rows = (max(1, round(count * reduced)) for count in frame.size)
        unknown = frame.unknown.intersection((Factor.WIDTH, Factor.LIGHT, Factor.THICKNESS, Factor.CADENCE))
        return copy.replace(frame, side=side, source="", content="", specimen="", columns=columns, rows=rows, unknown=unknown, estimated=frozenset[Factor](), gray=None)

    def beside(across: tuple[float, float], /) -> Iterator[Frame]:
        """Takes the largest square two drawings share, then parts of it in turning light."""
        shades = taken_in(View.WALL, lights) or lights
        size = max(1, round(min(across) / texel))
        step = min(across) / size
        left, top = ((length - min(across)) / 2.0 for length in across)
        squares = zip(((0, 0, size), *crops(size, size, CONTESTS, seed)), chain(shades[:1], cycle(shades)), strict=False)
        for nth, ((x, y, count), shade) in enumerate(squares):
            at = left + x * step, top + y * step
            yield Frame(side=side, light=shade.light, rig=shade.lighting, crop=nth, columns=count, rows=count, width=count * step, origin=at, unknown=frozenset((Factor.THICKNESS,)))

    squares = tuple(beside(bounds)) if not opposite and bounds is not None and texel > 0.0 else ()
    plain = requested(side, views, lights, thickness=thickness, pixels=pixels)
    match opposite, squares:
        case (_, *_), _:
            asked = (frame for frame in opposite if places.index(frame.place) % pieces == at)
        case _, (_, *_):
            asked = (frame for frame in plain if frame.place % pieces == at)
        case _:
            asked = (copy.replace(frame, place=frame.place * pieces + at) for frame in plain)
    refused = frozenset(Light).difference(named)
    shown = tracks(lit(frame) for frame in asked if (frame.view is None or frame.view in views) and frame.light not in refused)
    frames = (followed(frame) for track in shown for frame in watched(track))
    shared = (*placed(squares[:1], seed, bounds=bounds, sample="whole"), *placed(squares[1:], seed, bounds=bounds, sample="square"))
    return (*shared[at::pieces], *placed(frames, seed, bounds=bounds))


def placed(frames: Iterable[Frame], seed: int, /, *, bounds: tuple[float, float] | None = None, sample: str = "place") -> Iterator[Window]:
    """Finds each place of a view on a surface and gathers the pictures one window serves.

    Without bounds every place has a field of its own, so near the start that a 32 bit float tells its texels apart. Within them
    places spread evenly, a frame keeps an origin they hold, and a view too wide is drawn narrower, down to the width of the next
    one.

    Yields:
        Windows of each place, their frames naming the `sample` they show, one for all that share some of the surface.
    """

    def sized(frame: Frame, /) -> Iterator[Frame]:
        """Measures a whole thing by its bounds, no more of it than a picture of known width has room for, leaves out what has no width, and stands a camera off."""
        known, whole = Factor.WIDTH not in frame.unknown, tuple(frame.shot.whole * length for length in bounds or ())
        match whole:
            case (across, down) if across > 0.0:
                pitch, room = (frame.width / frame.columns, frame.extent) if known else (max(whole) / max(frame.size), whole)
                wide, high = min(across, room[0]), min(down, room[1])
                held = copy.replace(frame, width=wide, columns=max(1, round(wide / pitch)), rows=max(1, round(high / pitch)), unknown=frame.unknown - {Factor.WIDTH})
            case _ if known:
                held = frame
            case _:
                return
        yield held if (held.distance, held.pitch) != (None, None) else copy.replace(held, distance=held.form.away * max(held.extent))

    def field(view: View | None, place: int, size: tuple[float, float], /) -> tuple[tuple[float, float], tuple[float, float]]:
        """Corner and free lengths of the ground of a place: the bounds, or a field beside those of other views, or of half decades of width where none is named."""
        half = math.pow(10.0, 0.5 * math.ceil(2.0 * math.log10(max(size))))
        left, scale = _FIELDS.get(view, (0.5 * half, half))
        broad, deep = 8.0 * max(scale, size[0] / 4.0), 8.0 * max(scale, size[1] / 2.0)
        return ((8.0 * left, place * deep), (broad - size[0], deep - size[1])) if bounds is None else ((0.0, 0.0), bounds)

    def windows(view: View | None, place: int, held: tuple[Frame, ...], /) -> Iterator[Window]:
        whole = held[0].shot.whole > 0
        left, far, right, near = (max(lengths) for lengths in zip(*(frame.reach for frame in held), strict=True))
        size = left + right, far + near
        corners, domain = field(view, place, size)
        share = min(domain[0] / size[0], domain[1] / size[1])
        if share < 1.0 and not whole:
            fitting = share * (1.0 - 1e-9)
            narrower = (copy.replace(frame, width=fitting * frame.width, distance=frame.distance and fitting * frame.distance) for frame in held)
            yield from windows(view, place, tuple(narrower)) if share * SPAN >= 1.0 else ()
            return
        start = numpy.random.default_rng([seed, (*View, None).index(view)]).random(2)
        shares = numpy.full(2, 0.5) if whole else numpy.modf(start + place * numpy.array((0.7548776662466927, 0.5698402909980532)))[0]
        across, down = numpy.sum((corners, shares * numpy.maximum(numpy.subtract(domain, size), 0.0), (left, far)), axis=0).tolist()

        def corner(frame: Frame, /) -> tuple[float, float]:
            west, beyond, east, before = frame.reach
            match frame.origin, bounds:
                case (x, y), (wide, high) if not whole and 0.0 <= x <= wide - west - east + 1e-9 and 0.0 <= y <= high - beyond - before + 1e-9:
                    return x, y
                case _:
                    return across - west, down - beyond

        served = grouped(
            ((corner(frame), frame.reach, frame.width / frame.columns, frame.elevation, frame.distance, frame.form, frame.slope, frame.thickness, frame.backdrop), frame) for frame in held
        )
        for (at, (west, beyond, east, before), pitch, *_), group in served.items():
            yield Window(
                pitch=pitch,
                texels=(round((west + east) / pitch), round((beyond + before) / pitch)),
                origin=at,
                target=(west, beyond),
                frames=tuple(copy.replace(frame, origin=None if frame.pitch is None else at) for frame in group),
            )

    places = grouped(((frame.view, frame.place), own) for frame in frames for own in sized(frame))
    held = tuple(window for (view, place), group in places.items() for window in windows(view, place, group))
    for window in held:
        joined = frozenset(reachable((window,), lambda own: filter(own.meets, held)))
        first = next(at for at, other in enumerate(held, 1) if other in joined)
        yield copy.replace(window, frames=tuple(copy.replace(frame, specimen=f"{sample} {first}") for frame in window.frames))
