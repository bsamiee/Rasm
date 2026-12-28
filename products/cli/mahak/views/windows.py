"""Windows: the squares of a surface the frames of a study are drawn from, planned as a medium asks or as the pictures opposite were taken, and the crops two pictures share."""

from collections.abc import Iterable, Iterator
from itertools import starmap
import math
from typing import Final

import msgspec
import numpy

from rasm.mahak.rubric.attributes import TRIALS
from rasm.mahak.views.frames import Frame, requested, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import CROP, Form, STILL, View
from rasm.records.traversal import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_ROOM: Final = 8.0
_STEPS: Final = 2**20
_STANDOFF: Final = 1.5
_NEUTRAL: Final = (1.0, 1.0, 1.0)

# --- [TYPES] ----------------------------------------------------------------------------


class Window(msgspec.Struct, frozen=True, kw_only=True):
    """One square of a surface: its meters across, its corner in the material, its texels and the frames drawn of it."""

    across: float
    texels: int
    origin: tuple[float, float]
    frames: tuple[Frame, ...]

    def region(self, shape: tuple[int, int], bounds: tuple[float, float], /) -> tuple[int, int, int, int]:
        """Returns the left, top, width and height it takes of a map of `shape` pixels over `bounds` meters, rounded to native texels."""
        wide, high = (max(1, min(count, round(count * self.across / span))) for count, span in zip(shape, bounds, strict=True))
        left, top = (min(max(round(at / span * count), 0), count - size) for at, span, count, size in zip(self.origin, bounds, shape, (wide, high), strict=True))
        return left, top, wide, high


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
    """Plans what a drawing shows of some views.

    Frames `opposite` it decide width, camera, light, thickness, exposure and pixel count, view by view. Without
    them it shows what a complete study holds of each view, and crops beside another drawing.

    Args:
        side: Side the drawing stands on.
        views: Views to show.
        seed: Seed of every place, the same places on both sides.
        lights: Lights to show among those of each view.
        bounds: Meters the surface spans, the smaller of two drawings beside each other. A surface without them has no end.
        texel: Meters a texel spans in the coarser of two drawings beside each other, 0 for one alone.
        thickness: Meters light crosses in a substance that passes it.
        pixels: Side of a full-size still in place of its view's own.
        opposite: Frames of the other side, those left out that their view does not know in their light.

    Returns:
        Windows of each view, without views the surface is too small for. Every frame states its lamps, what a white surface is to read under them, and its camera distance where it looks along the plane.
    """
    chosen = frozenset(views)
    match tuple(opposite):
        case ():
            sizes = {} if pixels is None else {(STILL, STILL): (pixels, pixels)}
            asked = (
                msgspec.structs.replace(frame, columns=columns, rows=rows, resolution=min(columns, rows))
                for frame in requested(side, (view for view in View if view in chosen), thickness=thickness)
                for columns, rows in (sizes.get((frame.columns, frame.rows), (frame.columns, frame.rows)),)
            )
            pair = beside(side, bounds, texel, seed, lights=lights) if bounds is not None and texel > 0.0 else ()
        case facing:
            asked = (
                msgspec.structs.replace(frame, side=side, source="", content="", specimen="", bounds=None)
                for frame in facing
                if frame.view is not None and frame.view in chosen and not frame.crop and frame.condition in frame.view.shot.asked(frame.thickness)
            )
            pair = ()
    return (*pair, *placed((frame for frame in asked if frame.channel is not None or frame.light in lights), seed, bounds=bounds))


def placed(frames: Iterable[Frame], seed: int, /, *, bounds: tuple[float, float] | None = None) -> Iterator[Window]:
    """Finds each place of a view on a surface, centers every picture of it there and gathers those one window serves.

    Returns:
        Windows of each place, near enough to the start of a surface without bounds that a 32 bit float tells its texels apart. A frame keeps an origin the bounds of the surface hold, and a view of the whole thing takes its size from them and starts at its corner.
    """

    def scaled(frame: Frame, /) -> Iterator[Frame]:
        match frame:
            case Frame(width=float()):
                yield frame
            case Frame(view=View(shot=shot), columns=columns, rows=rows) if shot.whole and bounds is not None:
                wide, high = (max(1, round(max(columns, rows) * length / max(bounds))) for length in bounds)
                yield msgspec.structs.replace(frame, width=shot.whole * bounds[0], columns=wide, rows=high, resolution=min(wide, high))
            case _:
                return

    def windows(view: View | None, place: int, held: tuple[Frame, ...], /) -> Iterator[Window]:
        whole = view is not None and view.shot.whole > 0
        largest = max(frame.footprint for frame in held)
        room = largest + min(_ROOM, _STEPS * min((frame.span or 0.0) / max(frame.columns, frame.rows) for frame in held))
        domain = bounds or (room, room)
        shares = numpy.zeros(2) if whole else numpy.random.default_rng([seed, tuple(View).index(view) if view else len(View), place]).random(2)
        center = tuple(float(share) * (length - largest) + 0.5 * largest for share, length in zip(shares, domain, strict=True))

        def corner(frame: Frame, /) -> tuple[float, float]:
            reach = frame.footprint
            match frame.origin:
                case (x, y) if bounds is not None and (whole or all(0.0 <= at <= length - reach + 1e-9 for at, length in zip((x, y), bounds, strict=True))):
                    return x, y
                case _:
                    return center[0] - 0.5 * reach, center[1] - 0.5 * reach

        shown = (frame for frame in held if whole or largest <= min(domain))
        served = grouped(((corner(frame), frame.footprint, max(frame.columns, frame.rows), frame.elevation, frame.distance, frame.form, frame.thickness), frame) for frame in shown)
        for (at, across, longer, *_), group in served.items():
            first = group[0]
            upright = across == first.span
            yield Window(
                across=across,
                texels=round(longer * across / (first.span or across)),
                origin=at,
                frames=tuple(
                    msgspec.structs.replace(
                        frame,
                        origin=at if upright else None,
                        rig=frame.lighting,
                        distance=frame.distance or (None if upright else _STANDOFF * across),
                        white=frame.white or (_NEUTRAL if frame.light is not None else None),
                    )
                    for frame in group
                ),
            )

    places = grouped(((frame.view, frame.place), sized) for frame in frames for sized in scaled(frame))
    return (window for (view, place), held in places.items() for window in windows(view, place, held))


def beside(side: Side, bounds: tuple[float, float], texel: float, seed: int, /, *, lights: frozenset[Light]) -> Iterator[Window]:
    """Yields the largest square two drawings share at the coarser texel of both, and separated crops of it in turning light."""
    shades = tuple(light for light in Light if light in lights and light in View.ARM.shot.asked(None))
    pixels = max(1, round(min(bounds) / texel))
    step = min(bounds) / pixels
    left, top = ((length - min(bounds)) / 2.0 for length in bounds)

    def shown(crop: int, light: Light, x: int, y: int, size: int, /) -> Window:
        across, origin = size * step, (left + x * step, top + y * step)
        frame = Frame(side=side, light=light, rig=light.rig, white=_NEUTRAL, crop=crop, columns=size, rows=size, width=across, origin=origin, elevation=90.0, form=Form.PANEL, resolution=size)
        return Window(across=across, texels=size, origin=origin, frames=(frame,))

    if shades:
        yield shown(0, shades[0], 0, 0, pixels)
        yield from (shown(nth, shades[(nth - 1) % len(shades)], *square) for nth, square in enumerate(crops(pixels, pixels, TRIALS, seed), 1))


# --- [CROPS]


def crops(width: int, height: int, count: int, seed: int, /) -> Iterator[tuple[int, int, int]]:
    """Samples disjoint native squares by their left, top and side, on the grid that supports the largest of them."""
    grids = ((columns, math.ceil(count / columns)) for columns in range(1, count + 1))
    columns, rows = max(grids, key=lambda grid: min(width // grid[0], height // grid[1]))
    wide, high = width // columns, height // rows
    size = min(wide, high, CROP)
    draw = numpy.random.default_rng(seed)
    cells = draw.permutation(columns * rows)[:count]
    offsets = draw.integers((wide - size + 1, high - size + 1), size=(count, 2))
    return ((int(index % columns * wide + x), int(index // columns * high + y), size) for index, (x, y) in zip(cells, offsets, strict=True) if size > 0)


def shared(first: Frame, second: Frame, /) -> tuple[Frame, Frame] | None:
    """Cuts two pictures to the meters both hold, at the pixel pitch of the coarser.

    Returns:
        Both pictures at one scale and size, those without a width as wholes of one shape. None where one alone states a width, or where a slanted camera or an object leaves nothing to crop.
    """
    pair = (first, second)
    match first.width, second.width:
        case float(), float():
            extents = tuple((width, width * frame.rows / frame.columns) for frame in pair for width in (frame.width or 0.0,))
        case None, None:
            extents = tuple((1.0, frame.rows / frame.columns) for frame in pair)
        case _:
            return None
    wide, high = (min(lengths) for lengths in zip(*extents, strict=True))
    regions = tuple((frame.columns * wide / across, frame.rows * high / tall) for frame, (across, tall) in zip(pair, extents, strict=True))
    columns = max(1, math.floor(min(region[0] for region in regions) + 1e-6))
    rows = max(1, round(columns * high / wide))
    fixed = any(frame.form is Form.OBJECT or (frame.elevation or 90.0) < 90.0 for frame in pair)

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
