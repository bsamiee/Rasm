"""The parts of a surface that frames are drawn from, as the pictures opposite were taken or as a medium is shown."""

from collections.abc import Iterable, Iterator, Mapping
import copy
from itertools import accumulate, chain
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

_SPANS: Final = sorted((view.shot.across, view) for view in View if view.shot.across)
_FIELDS: Final[Mapping[View | None, tuple[float, float]]] = {view: (left, span) for (span, view), left in zip(_SPANS, accumulate((span for span, _ in _SPANS), initial=0.0), strict=False)}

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
    views: Iterable[View],
    seed: int,
    /,
    *,
    lights: tuple[Conditions, ...] = STANDARD,
    bounds: tuple[float, float] | None = None,
    texel: float = 0.0,
    thickness: float | None = None,
    pixels: int | None = None,
    opposite: Iterable[Frame] = (),
    piece: tuple[int, int] = (0, 1),
) -> tuple[Window, ...]:
    """Plans what a drawing shows: every picture opposite as it was taken, or without one what a medium is judged in, and crops beside another drawing.

    `bounds` are the meters the surface spans and `texel` those of a texel, the smaller and the coarser of two drawings. A
    surface without bounds has no end, and one drawing alone has no texel. `piece` is the number of the thing, from 0, and
    how many share the places. The first of the `lights` stands in where nobody knows that of a picture opposite.

    Returns:
        Windows of each view, without views the surface is far too small for and pictures of unknown width.
    """

    def followed(track: tuple[Frame, ...], /) -> Iterator[Frame]:
        """Takes what a judge looks at of a still or clip as it was taken, and in the first light asked for where nobody knows its own."""
        asked = {held.light: held for held in lights}
        first = next(asked[light] for light in (*track[0].shot.lights, *asked) if light in asked).lighting
        dark = {Factor.LIGHT, Factor.LAMPS} <= track[0].unknown
        for frame in watched(track):
            reduced = min(1.0, (pixels or 8192) / max(frame.columns, frame.rows))
            columns, rows = (max(1, round(count * reduced)) for count in (frame.columns, frame.rows))
            unknown = frame.unknown.intersection((Factor.WIDTH,))
            taken = copy.replace(frame, side=side, source="", content="", specimen="", columns=columns, rows=rows, unknown=unknown, estimated=frozenset[Factor]())
            yield taken.under(first) if dark else taken

    def beside(across: tuple[float, float], /) -> Iterator[Frame]:
        """Takes the largest square two drawings share, then separate squares of it in turning light."""
        shades = taken_in(View.WALL, lights)
        size = max(1, round(min(across) / texel))
        step = min(across) / size
        left, top = ((length - min(across)) / 2.0 for length in across)
        for nth, (x, y, count) in enumerate(((0, 0, size), *crops(size, size, CONTESTS, seed)) if shades else ()):
            shade = shades[max(nth - 1, 0) % len(shades)]
            yield Frame(side=side, light=shade.light, rig=shade.lighting, crop=nth, columns=count, rows=count, width=count * step, origin=(left + x * step, top + y * step))

    chosen, facing, (at, pieces) = frozenset(views), tuple(opposite), piece
    plain = requested(side, (view for view in View if view in chosen), lights, thickness=thickness, pixels=pixels)
    asked = (frame for frame in facing if frame.place % pieces == at) if facing else (copy.replace(frame, place=frame.place * pieces + at) for frame in plain)
    refused = frozenset(Light).difference(held.light for held in lights)
    shown = tracks(frame for frame in asked if (frame.view is None or frame.view in chosen) and frame.light not in refused)
    squares = tuple(beside(bounds)) if not facing and bounds is not None and texel > 0.0 else ()
    frames = chain.from_iterable(map(followed, shown))
    return (*placed(squares[:1], seed, bounds=bounds, sample="whole"), *placed(squares[1:], seed, bounds=bounds, sample="square"), *placed(frames, seed, bounds=bounds))


def placed(frames: Iterable[Frame], seed: int, /, *, bounds: tuple[float, float] | None = None, sample: str = "place") -> Iterator[Window]:
    """Finds each place of a view on a surface, centers every picture of it there and gathers those one window serves.

    Without bounds every place has a field of its own, near enough to the start that a 32 bit float tells its texels apart. A
    bounded surface spreads its places evenly, where a frame keeps an origin the bounds hold. A view too wide for it is
    drawn narrower, down to the width of the next one.

    Yields:
        Windows of each place, their frames naming the `sample` they show, one for all windows that share some of the surface.
    """

    def sized(frame: Frame, /) -> Iterator[Frame]:
        """Measures a whole thing by its bounds, leaves out what has no width, and stands off a camera that needs a distance."""
        match frame.shot.whole, bounds:
            case _ if Factor.WIDTH not in frame.unknown:
                yield copy.replace(frame, distance=frame.form.away * max(frame.extent)) if frame.distance is None and frame.pitch is None else frame
            case whole, (across, down) if whole:
                wide, high = (max(1, round(max(frame.columns, frame.rows) * length / max(across, down))) for length in (across, down))
                yield copy.replace(frame, width=whole * across, columns=wide, rows=high, unknown=frozenset[Factor]())
            case _:
                return

    def field(view: View | None, place: int, size: tuple[float, float], /) -> tuple[tuple[float, float], tuple[float, float]]:
        """Corner and free lengths of the field a place has to itself, beside those of every other view, or half decade of width where none is named."""
        half = math.pow(10.0, 0.5 * math.ceil(2.0 * math.log10(max(size))))
        left, scale = _FIELDS.get(view, (0.5 * half, half))
        broad, deep = 8.0 * max(scale, size[0] / 4.0), 8.0 * max(scale, size[1] / 2.0)
        return (8.0 * left, place * deep), (broad - size[0], deep - size[1])

    def windows(view: View | None, place: int, held: tuple[Frame, ...], /) -> Iterator[Window]:
        whole = held[0].shot.whole > 0
        left, far, right, near = (max(lengths) for lengths in zip(*(frame.reach for frame in held), strict=True))
        size = left + right, far + near
        share = 1.0 if whole or bounds is None else min(bounds[0] / size[0], bounds[1] / size[1])
        if share < 1.0:
            fitting = share * (1.0 - 1e-9)
            narrower = (copy.replace(frame, width=fitting * frame.width, distance=frame.distance and fitting * frame.distance) for frame in held)
            yield from windows(view, place, tuple(narrower)) if share * SPAN >= 1.0 else ()
            return
        start = numpy.random.default_rng([seed, len(View) if view is None else tuple(View).index(view)]).random(2)
        shares = numpy.zeros(2) if whole else numpy.modf(start + place * numpy.array((0.7548776662466927, 0.5698402909980532)))[0]
        corners, domain = field(view, place, size) if bounds is None else ((0.0, 0.0), bounds)
        middle = tuple(corner + float(share) * (length - span) + before for corner, share, length, span, before in zip(corners, shares, domain, size, (left, far), strict=True))

        def corner(frame: Frame, /) -> tuple[float, float]:
            west, beyond, east, before = frame.reach
            match frame.origin, bounds:
                case (x, y), (wide, high) if whole or (0.0 <= x <= wide - west - east + 1e-9 and 0.0 <= y <= high - beyond - before + 1e-9):
                    return x, y
                case _:
                    return middle[0] - west, middle[1] - beyond

        served = grouped(((corner(frame), frame.reach, frame.width / frame.columns, frame.elevation, frame.distance, frame.form, frame.thickness), frame) for frame in held)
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
