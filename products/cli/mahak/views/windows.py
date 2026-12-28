"""Windows: the parts of a surface the frames of a study are drawn from, taken as the pictures opposite were or as a medium is shown where none stand there."""

from collections.abc import Iterable, Iterator, Mapping
import copy
from itertools import accumulate, chain
import math
from typing import Final

import msgspec
import numpy

from rasm.mahak.rubric.attributes import CONTESTS
from rasm.mahak.views.frames import Frame, requested, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import crops, tracks, watched
from rasm.mahak.views.shots import Form, Scale, SPAN, View
from rasm.records.iterables import grouped, reachable

# --- [VALUES] ---------------------------------------------------------------------------

_FIELD: Final = 8.0
_SCALES: Final = sorted(((view, view.shot.across) for view in View if view.shot.across is not None), key=lambda row: row[1])
_FIELDS: Final[Mapping[View | None, tuple[float, float]]] = {view: (left, scale) for (view, scale), left in zip(_SCALES, accumulate((scale for _, scale in _SCALES), initial=0.0), strict=False)}

# --- [TYPES] ----------------------------------------------------------------------------


class Window(msgspec.Struct, frozen=True, kw_only=True):
    """A rectangle of a surface: the meters a texel spans, its columns and rows of them, its corner in the material, the meters right and down of that where its cameras look, and the frames drawn of it."""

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

# --- [PLANS]


def planned(
    side: Side,
    views: Iterable[View],
    seed: int,
    /,
    *,
    lights: frozenset[Light] = frozenset(Light),
    bounds: tuple[float, float] | None = None,
    texel: float = 0.0,
    thickness: float | None = None,
    pixels: int | None = None,
    opposite: Iterable[Frame] = (),
    piece: tuple[int, int] = (0, 1),
) -> tuple[Window, ...]:
    """Plans what a drawing shows.

    Frames `opposite` it decide its views, width, camera, light, thickness, exposure, size and moments, picture by
    picture. Without them it shows what a medium is judged in, and crops beside another drawing.

    Args:
        side: Side the drawing stands on.
        views: Views to show. A picture opposite that names none is always shown.
        seed: Seed of every place, the same places on both sides.
        lights: Lights to show, the first of them where a picture opposite names none.
        bounds: Meters the surface spans, the smaller of two drawings beside each other. A surface without them has no end.
        texel: Meters a texel spans in the coarser of two drawings beside each other, 0 for one alone.
        thickness: Meters light crosses in a substance that passes it.
        pixels: Longest side of a drawn still, in place of its view's own or of the one opposite where that has more.
        opposite: Frames of the other side.
        piece: Number of the thing drawn, from 0, and how many of its kind share the places between them.

    Returns:
        Windows of each view, without views the surface is far too small for and pictures no width is known of. Every frame states its lamps, what a white surface is to read under them, and its camera distance where it looks along the plane.
    """
    chosen, facing, (at, pieces) = frozenset(views), tuple(opposite), piece
    plain = requested(side, (view for view in View if view in chosen), thickness=thickness, pixels=pixels)
    asked = (frame for frame in facing if frame.place % pieces == at) if facing else (copy.replace(frame, place=frame.place * pieces + at) for frame in plain)
    shown = tracks(frame for frame in asked if (frame.view is None or frame.view in chosen) and (frame.light is None or frame.light in lights))
    whole, *squares = beside(side, bounds, texel, seed, lights) if not facing and bounds is not None and texel > 0.0 else (None,)
    frames = chain.from_iterable(followed(track, side, lights, pixels or 8192) for track in shown)
    return (*placed(filter(None, (whole,)), seed, bounds=bounds, sample="whole"), *placed(squares, seed, bounds=bounds, sample="square"), *placed(frames, seed, bounds=bounds))


def followed(track: tuple[Frame, ...], side: Side, lights: frozenset[Light], limit: int, /) -> Iterator[Frame]:
    """States the drawings that stand beside a still, or beside the pictures of a clip a judge looks at: taken as those were, under the first light asked for where they name none, and no larger than a limit."""
    first, last = (track[at].time or 0.0 for at in (0, -1))
    shot = track[0].shot
    turn = shot.turn if len({frame.rig for frame in track}) == 1 else 0.0
    assumed = next((light for light in (*shot.lights, *Light) if light in lights), Light.OVERCAST)
    for frame in watched(track):
        reduced = min(1.0, limit / max(frame.columns, frame.rows))
        columns, rows = (max(1, round(count * reduced)) for count in (frame.columns, frame.rows))
        begun = Frame.of(side, frame, place=frame.place)
        height = 90.0 if begun.elevation is None else begun.elevation
        taken = copy.replace(
            begun,
            specimen="",
            estimated=frozenset(),
            light=frame.light or assumed,
            form=begun.form or Form.PANEL,
            scale=Scale.STATED,
            slowdown=frame.slowdown or 1.0,
            elevation=height,
            columns=columns,
            rows=rows,
        )
        share = ((frame.time or 0.0) - first) / (last - first) if last > first else 0.0
        rig = None if frame.channel is not None or taken.lighting is None else taken.lighting.turned(turn * share)
        yield copy.replace(taken, light=frame.light, rig=rig)


def beside(side: Side, bounds: tuple[float, float], texel: float, seed: int, lights: frozenset[Light], /) -> Iterator[Frame]:
    """States the largest square two drawings share at the coarser texel of both, then separate squares of it in turning light."""
    shades = tuple(light for light in View.WALL.shot.lights if light in lights)
    pixels = max(1, round(min(bounds) / texel))
    step = min(bounds) / pixels
    left, top = ((length - min(bounds)) / 2.0 for length in bounds)
    squares = ((0, 0, pixels), *crops(pixels, pixels, CONTESTS, seed)) if shades else ()
    held = Frame(side=side, elevation=90.0, form=Form.PANEL)
    return (
        copy.replace(held, light=shades[max(nth - 1, 0) % len(shades)], crop=nth, columns=size, rows=size, width=size * step, origin=(left + x * step, top + y * step))
        for nth, (x, y, size) in enumerate(squares)
    )


# --- [PLACES]


def placed(frames: Iterable[Frame], seed: int, /, *, bounds: tuple[float, float] | None = None, sample: str = "place") -> Iterator[Window]:
    """Finds each place of a view on a surface, centers every picture of it there and gathers those one window serves.

    A surface without bounds gives every place a field of its own, so no two of them share any of it, near enough
    to the start that a 32 bit float tells its texels apart. A bounded one spreads its places as evenly as it can,
    where a frame keeps an origin the bounds hold, and a view of the whole thing takes its size from them. A view
    somewhat too wide for them is drawn narrower, down to the width of the next one.

    Yields:
        Windows of each place, their frames naming the `sample` of the surface they show, one for all windows that share some of it, as only places apart are draws of their own.
    """

    def sized(frame: Frame, /) -> Iterator[Frame]:
        match frame:
            case Frame(extent=(across, down)):
                away = 8.0 if frame.slanted else 3.0 if frame.form is Form.OBJECT else None
                yield copy.replace(frame, distance=frame.distance or (None if away is None else away * max(across, down)))
            case Frame(columns=columns, rows=rows) if frame.shot.whole and bounds is not None:
                wide, high = (max(1, round(max(columns, rows) * length / max(bounds))) for length in bounds)
                yield copy.replace(frame, width=frame.shot.whole * bounds[0], columns=wide, rows=high)
            case _:
                return

    def windows(view: View | None, place: int, held: tuple[Frame, ...], /) -> Iterator[Window]:
        whole = held[0].shot.whole > 0
        left, far, right, near = (max(lengths) for lengths in zip(*(frame.reach for frame in held), strict=True))
        size = left + right, far + near
        share = 1.0 if whole or bounds is None else min(bounds[0] / size[0], bounds[1] / size[1])
        if share < 1.0:
            fitting = share * (1.0 - 1e-9)
            narrower = (copy.replace(frame, width=fitting * (frame.width or 0.0), distance=None if frame.distance is None else fitting * frame.distance) for frame in held)
            yield from windows(view, place, tuple(narrower)) if share * SPAN >= 1.0 else ()
            return
        start = numpy.random.default_rng([seed, len(View) if view is None else tuple(View).index(view)]).random(2)
        shares = numpy.zeros(2) if whole else numpy.modf(start + place * numpy.array((0.7548776662466927, 0.5698402909980532)))[0]
        corners, domain = _field(view, place, size) if bounds is None else ((0.0, 0.0), bounds)
        middle = tuple(corner + float(share) * (length - span) + before for corner, share, length, span, before in zip(corners, shares, domain, size, (left, far), strict=True))

        def corner(frame: Frame, /) -> tuple[float, float]:
            west, beyond, east, before = frame.reach
            match frame.origin, bounds:
                case (x, y), (wide, high) if whole or (0.0 <= x <= wide - west - east + 1e-9 and 0.0 <= y <= high - beyond - before + 1e-9):
                    return x, y
                case _:
                    return middle[0] - west, middle[1] - beyond

        served = grouped(((corner(frame), frame.reach, (frame.width or 0.0) / frame.columns, frame.elevation, frame.distance, frame.form, frame.thickness), frame) for frame in held)
        for (at, (west, beyond, east, before), pitch, *_), group in served.items():
            lit = ((frame, frame.lighting) for frame in group)
            yield Window(
                pitch=pitch,
                texels=(round((west + east) / pitch), round((beyond + before) / pitch)),
                origin=at,
                target=(west, beyond),
                frames=tuple(copy.replace(frame, origin=None if frame.pitch is None else at, rig=rig, white=frame.white or (None if rig is None else (1.0, 1.0, 1.0))) for frame, rig in lit),
            )

    places = grouped(((frame.view, frame.place), own) for frame in frames for own in sized(frame))
    held = tuple(window for (view, place), group in places.items() for window in windows(view, place, group))
    for window in held:
        joined = frozenset(reachable((window,), lambda own: filter(own.meets, held)))
        first = next(at for at, other in enumerate(held, 1) if other in joined)
        yield copy.replace(window, frames=tuple(copy.replace(frame, specimen=f"{sample} {first}") for frame in window.frames))


def _field(view: View | None, place: int, size: tuple[float, float], /) -> tuple[tuple[float, float], tuple[float, float]]:
    """Corner and free lengths of the field a place of a view has to itself, side by side with those of every other view, or of every other half decade of width where the picture names none."""
    half = math.pow(10.0, 0.5 * math.ceil(2.0 * math.log10(max(size))))
    left, scale = _FIELDS.get(view, (0.5 * half, half))
    broad, deep = _FIELD * max(scale, size[0] / 4.0), _FIELD * max(scale, size[1] / 2.0)
    return (_FIELD * left, place * deep), (broad - size[0], deep - size[1])
