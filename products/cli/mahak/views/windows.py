"""Windows: the parts of a surface the frames of a study are drawn from, taken as the pictures opposite were or as a medium is shown where none stand there."""

from collections.abc import Iterable, Iterator, Mapping
from itertools import accumulate, chain
import math
from typing import Final

import msgspec
import numpy

from rasm.mahak.rubric.attributes import CONTESTS
from rasm.mahak.views.frames import Frame, requested, Scale, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import crops, watched
from rasm.mahak.views.shots import Form, STILL, View
from rasm.records.mappings import grouped
from rasm.records.traversal import reachable

# --- [VALUES] ---------------------------------------------------------------------------

LARGEST: Final = 8192
_FIELD: Final = 8.0
_SPREAD: Final = (0.7548776662466927, 0.5698402909980532)
_STANDOFF: Final = 8.0
_AROUND: Final = 3.0
_NEUTRAL: Final = (1.0, 1.0, 1.0)
_SCALES: Final[Mapping[View, float]] = {view: view.shot.across for view in sorted(View, key=lambda view: view.shot.across or 0.0) if view.shot.across is not None}
_COLUMNS: Final[Mapping[View, float]] = dict(zip(_SCALES, accumulate(_SCALES.values(), initial=0.0), strict=False))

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

    Returns:
        Windows of each view, without views the surface is too small for and pictures no width is known of. Every frame states its lamps, what a white surface is to read under them, and its camera distance where it looks along the plane.
    """
    chosen = frozenset(views)
    match tuple(opposite):
        case ():
            sizes = {} if pixels is None else {(STILL, STILL): (pixels, pixels)}
            asked = tuple(
                msgspec.structs.replace(frame, columns=columns, rows=rows, resolution=min(columns, rows))
                for frame in requested(side, (view for view in View if view in chosen), thickness=thickness)
                for columns, rows in (sizes.get((frame.columns, frame.rows), (frame.columns, frame.rows)),)
            )
            pair = beside(side, bounds, texel, seed, lights=lights) if bounds is not None and texel > 0.0 else ()
        case facing:
            shown = grouped((frame.track, frame) for frame in facing if frame.view is None or frame.view in chosen)
            asked = tuple(followed(frame, side, share, lights, pixels or LARGEST) for track in shown.values() for frame, share in _paced(track))
            pair = ()
    clips = grouped((frame.track, frame) for frame in asked if frame.channel is not None or frame.light is None or frame.light in lights)
    return (*pair, *placed(chain.from_iterable(map(watched, clips.values())), seed, bounds=bounds))


def _paced(track: tuple[Frame, ...], /) -> Iterator[tuple[Frame, float]]:
    """Gives every picture of a clip the share of it that has passed, 0 for a still."""
    times = tuple(frame.time or 0.0 for frame in track)
    first, last = min(times), max(times)
    return ((frame, (time - first) / (last - first) if last > first else 0.0) for frame, time in zip(track, times, strict=True))


def followed(frame: Frame, side: Side, share: float, lights: frozenset[Light], limit: int, /) -> Frame:
    """States the drawing that stands beside a picture: taken as that was, under the first light asked for where it names none, and no larger than a limit."""
    reduced = min(1.0, limit / max(frame.columns, frame.rows))
    columns, rows = (max(1, round(count * reduced)) for count in (frame.columns, frame.rows))
    among = frame.view.shot.lights if frame.view is not None else ()
    assumed = next((light for light in (*among, *Light) if light in lights), Light.OVERCAST)
    light = frame.light or assumed
    rig = None if frame.channel is not None else frame.rig or (light.rig if frame.view is None else frame.view.shot.lighting(light, share, elevation=frame.elevation))
    return msgspec.structs.replace(
        frame,
        side=side,
        source="",
        content="",
        specimen="",
        bounds=None,
        rig=rig,
        form=frame.form or Form.PANEL,
        scale=Scale.STATED,
        slowdown=frame.slowdown or 1.0,
        elevation=90.0 if frame.elevation is None else frame.elevation,
        columns=columns,
        rows=rows,
        resolution=min(columns, rows),
    )


def placed(frames: Iterable[Frame], seed: int, /, *, bounds: tuple[float, float] | None = None) -> Iterator[Window]:
    """Finds each place of a view on a surface, centers every picture of it there and gathers those one window serves.

    A surface without bounds gives every place a field of its own, so no two of them share any of it, near enough
    to the start that a 32 bit float tells its texels apart. A bounded one spreads its places as evenly as it can.

    Returns:
        Windows of each place, the frames naming the sample of the surface they show, which windows that share some of it have in common. A frame keeps an origin the bounds of the surface hold, and a view of the whole thing takes its size from them and starts at its corner.
    """

    def scaled(frame: Frame, /) -> Iterator[Frame]:
        match frame:
            case Frame(width=float(), span=float(span)):
                away = _STANDOFF if frame.slanted else _AROUND if frame.form is Form.OBJECT else None
                yield msgspec.structs.replace(frame, distance=frame.distance or (None if away is None else away * span))
            case Frame(view=View(shot=shot), columns=columns, rows=rows) if shot.whole and bounds is not None:
                wide, high = (max(1, round(max(columns, rows) * length / max(bounds))) for length in bounds)
                yield msgspec.structs.replace(frame, width=shot.whole * bounds[0], columns=wide, rows=high, resolution=min(wide, high))
            case _:
                return

    def windows(view: View | None, place: int, held: tuple[Frame, ...], /) -> Iterator[Window]:
        whole = view is not None and view.shot.whole > 0
        left, far, right, near = (max(lengths) for lengths in zip(*(frame.reach for frame in held), strict=True))
        size = left + right, far + near
        start = numpy.random.default_rng([seed, len(View) if view is None else tuple(View).index(view)]).random(2)
        shares = numpy.zeros(2) if whole else numpy.modf(start + place * numpy.array(_SPREAD))[0]
        column, (broad, deep) = _field(view, size)
        corners, domain = ((column, place * deep), (broad - size[0], deep - size[1])) if bounds is None else ((0.0, 0.0), bounds)
        middle = tuple(corner + float(share) * (length - span) + before for corner, share, length, span, before in zip(corners, shares, domain, size, (left, far), strict=True))

        def corner(frame: Frame, /) -> tuple[float, float]:
            match frame.origin:
                case (x, y) if bounds is not None and (whole or all(0.0 <= at <= length - span + 1e-9 for at, length, span in zip((x, y), bounds, size, strict=True))):
                    return x, y
                case _:
                    return middle[0] - frame.reach[0], middle[1] - frame.reach[1]

        shown = (frame for frame in held if whole or all(span <= length for span, length in zip(size, domain, strict=True)))
        served = grouped(((corner(frame), frame.reach, (frame.width or 0.0) / frame.columns, frame.elevation, frame.distance, frame.form, frame.thickness), frame) for frame in shown)
        for (at, (west, beyond, east, before), pitch, *_), group in served.items():
            yield Window(
                pitch=pitch,
                texels=(round((west + east) / pitch), round((beyond + before) / pitch)),
                origin=at,
                target=(west, beyond),
                frames=tuple(
                    msgspec.structs.replace(frame, origin=None if frame.pitch is None else at, rig=rig, white=frame.white or (_NEUTRAL if rig is not None else None))
                    for frame in group
                    for rig in (frame.lighting,)
                ),
            )

    places = grouped(((frame.view, frame.place), sized) for frame in frames for sized in scaled(frame))
    return sampled("place", tuple(window for (view, place), held in places.items() for window in windows(view, place, held)))


def _field(view: View | None, size: tuple[float, float], /) -> tuple[float, tuple[float, float]]:
    """Left edge and lengths of the field a place of a view has to itself, side by side with those of every other view, or of every other half decade of width where the picture names none."""
    match view:
        case View() if view in _COLUMNS:
            scale, left = _SCALES[view], _FIELD * _COLUMNS[view]
        case _:
            scale = math.pow(10.0, 0.5 * math.ceil(2.0 * math.log10(max(size))))
            left = 0.5 * _FIELD * scale
    return left, (_FIELD * max(scale, size[0] / 4.0), _FIELD * max(scale, size[1] / 2.0))


def sampled(name: str, windows: tuple[Window, ...], /) -> Iterator[Window]:
    """Names the sample of the surface each window shows, one for all that share some of it, as only places apart are draws of their own."""
    joined = {window: next(at for at, other in enumerate(windows) if other in group) for window in windows for group in (frozenset(reachable((window,), lambda held: filter(held.meets, windows))),)}
    return (msgspec.structs.replace(window, frames=tuple(msgspec.structs.replace(frame, specimen=f"{name} {at + 1}") for frame in window.frames)) for window, at in joined.items())


def beside(side: Side, bounds: tuple[float, float], texel: float, seed: int, /, *, lights: frozenset[Light]) -> Iterator[Window]:
    """Yields the largest square two drawings share at the coarser texel of both, and separate squares of it in turning light, each a sample of its own."""
    shades = tuple(light for light in Light if light in lights and light in View.ARM.shot.asked(None))
    pixels = max(1, round(min(bounds) / texel))
    step = min(bounds) / pixels
    left, top = ((length - min(bounds)) / 2.0 for length in bounds)

    def shown(crop: int, light: Light, x: int, y: int, size: int, /) -> Window:
        across, origin = size * step, (left + x * step, top + y * step)
        frame = Frame(side=side, light=light, rig=light.rig, white=_NEUTRAL, crop=crop, columns=size, rows=size, width=across, origin=origin, elevation=90.0, form=Form.PANEL, resolution=size)
        return Window(pitch=step, texels=(size, size), origin=origin, target=(0.5 * across, 0.5 * across), frames=(frame,))

    if shades:
        yield shown(0, shades[0], 0, 0, pixels)
        yield from sampled("square", tuple(shown(nth, shades[(nth - 1) % len(shades)], *square) for nth, square in enumerate(crops(pixels, pixels, CONTESTS, seed), 1)))
