"""Patches: the squares of a surface the views of a kit are drawn from, each with the frames it gives, planned here and drawn by the scene inside a sandbox."""

from collections.abc import Iterator, Mapping
from enum import auto, StrEnum
import math
from typing import Self

import msgspec
import numpy

from rasm.mahak.evidence import digest
from rasm.mahak.grading import Channel, CROP, Form, Light, Shot, STILL, View

# --- [TYPES] ----------------------------------------------------------------------------


class Side(StrEnum):
    """Whose picture a frame holds."""

    OURS = auto()
    REFERENCE = auto()


class Frame(msgspec.Struct, frozen=True, kw_only=True):
    """One picture of a kit at one pixel for each pixel a judge sees.

    A frame without a view stands beside the reference at the reference's own texel size. One with a
    `channel` is a map, `crop` counts the crops at full size from 1, `place` the places of one
    material and `time` the seconds into a film. `columns` counts its pixels across and `width` the
    meters they span where known.
    """

    side: Side
    source: str = ""
    folder: str = ""
    content: str = ""
    view: View | None = None
    light: Light | None = None
    channel: Channel | None = None
    crop: int = 0
    place: int = 0
    time: float | None = None
    index: int | None = None
    columns: int = 0
    rows: int = 0
    width: float | None = None
    source_size: tuple[int, int] | None = None
    bounds: tuple[float, float, float, float] | None = None
    origin: tuple[float, float] | None = None
    elevation: float | None = None
    form: Form | None = None
    setting: str = ""
    resolution: int | None = None
    rate: float | None = None

    @property
    def moving(self) -> bool:
        """Whether the frame belongs to a clip, including sequences with no stated rate."""
        return self.time is not None or self.index is not None

    def region(self, x: int, y: int, size: int = CROP, /) -> tuple[int, int, int]:
        """Largest fitting square centered as closely as possible on the requested pixel."""
        side = min(size, self.columns, self.rows)
        return max(0, min(x - side // 2, self.columns - side)), max(0, min(y - side // 2, self.rows - side)), side

    @property
    def pitch(self) -> float | None:
        """Meters per pixel where the viewing plane admits a uniform scale."""
        return self.width / self.columns if self.width is not None and self.elevation in {None, 90.0} else None

    def position(self, x: float, y: float, /) -> tuple[float, float] | None:
        """Specimen coordinates in meters from a point measured from the top-left edge."""
        pitch = self.pitch
        return (self.origin[0] + x * pitch, self.origin[1] + y * pitch) if pitch is not None and self.origin is not None else None

    def source_pixel(self, x: int, y: int, /) -> tuple[float, float]:
        """Center of a displayed pixel in the oriented source raster, in pixel-center coordinates."""
        left, top, width, height = self.bounds or (0, 0, self.columns, self.rows)
        return left + (x + 0.5) * width / self.columns - 0.5, top + (y + 0.5) * height / self.rows - 0.5

    def cropped(self, number: int, x: int, y: int, size: int, /) -> Self:
        """Keeps the original source window, native resolution and specimen origin of a square crop."""
        left, top, width, height = self.bounds or (0, 0, self.columns, self.rows)
        dx, dy = width / self.columns, height / self.rows
        return msgspec.structs.replace(
            self,
            crop=number,
            columns=size,
            rows=size,
            bounds=(left + dx * x, top + dy * y, size * dx, size * dy),
            resolution=round(size * self.resolution / min(self.columns, self.rows)) if self.resolution is not None else None,
            origin=self.position(x, y),
            width=self.width * size / self.columns if self.width is not None else None,
        )

    @property
    def track(self) -> tuple[str, str, bool, int, str]:
        """Keeps changes of light and place together for stills and separate for clips."""
        return self.view or "", self.setting, self.moving, self.place if self.moving else 0, (self.light or self.channel or "") if self.moving else ""

    @property
    def description(self) -> str:
        """Observable viewing conditions without producer identity or attribution."""
        dimensions = (("m across", self.width), ("° elevation", self.elevation), ("s", self.time), ("fps", self.rate), ("frame", self.index))
        return ", ".join((
            f"{self.columns} by {self.rows} px",
            *(item for item in (self.view, self.light, self.form, self.channel) if item is not None),
            *(f"{amount:g} {unit}" for unit, amount in dimensions if amount is not None),
            *(f"crop {number}" for number in (self.crop,) if number),
        ))

    @property
    def match(self) -> str:
        """Name shared by both sides of a view, down to the crop and presentation time."""
        numbered = (f"{key}{number}" for key, number in (("crop", self.crop), ("place", self.place)) if number)
        moment = (f"{self.time:.6f}s" if self.time is not None else None, f"frame{self.index}" if self.index is not None else None)
        return "-".join(filter(None, (self.view, self.light, self.channel, *numbered, *moment, digest(self.setting) if self.setting else None)))

    @property
    def file(self) -> str:
        """Name of the picture inside its kit."""
        return f"{'-'.join(filter(None, (self.side, self.match)))}.png"

    @property
    def shot(self) -> Shot:
        """Camera and lamps of the view, straight in front where the frame stands beside a reference."""
        return (self.view or View.ARM).shot


class Patch(msgspec.Struct, frozen=True, kw_only=True):
    """One square of a surface: its meters across, its corner in the material, its texels and the frames drawn of it."""

    across: float
    texels: int
    origin: tuple[float, float]
    frames: tuple[Frame, ...]

    def window(self, shape: tuple[int, int], bounds: tuple[float, float], /) -> tuple[int, int, int, int]:
        """Returns the source pixels occupied by this patch after rounding to native texels."""
        wide, high = (max(1, min(count, round(count * self.across / span))) for count, span in zip(shape, bounds, strict=True))
        left, top = (min(max(round(at / span * count), 0), count - size) for at, span, count, size in zip(self.origin, bounds, shape, (wide, high), strict=True))
        return left, top, wide, high


class Relief(msgspec.Struct, frozen=True):
    """Meters the full range of a height map stands for, 0 for false relief, and the level from 0 to 1 most of it lies under."""

    meters: float = 0.0
    datum: float = 1.0


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """What one sandbox draws: a patch of the shaders built beside it, or of the maps beside it where their relief is stated."""

    patch: Patch
    relief: Relief | None = None


class Facts(msgspec.Struct, frozen=True, kw_only=True):
    """What the scene found while it drew a patch: why it is void, and what moves as the camera does, in shares of the mean color and in Oklab lightness."""

    faults: tuple[str, ...] = ()
    omitted: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}
    renderer: str = ""
    output_transform: str = ""
    settings: Mapping[str, str] = {}


# --- [OPERATIONS] -----------------------------------------------------------------------


def viewed(side: Side, view: View, seed: int, /, *, lights: frozenset[Light], pixels: int | None = None, bounds: tuple[float, float] | None = None) -> Iterator[Patch]:
    """Plans full-size stills and every camera sample in physical coordinates."""
    shot = view.shot
    wide = pixels if pixels is not None and shot.pixels == STILL else shot.pixels
    upright = shot.elevation >= math.pi / 2.0
    extent = shot.across if upright else 2.0 * shot.across
    domain = bounds or (extent + 8.0, extent + 8.0)
    active = tuple(light for light in shot.lights if light in lights)

    def origin(shares: tuple[float, float], /) -> tuple[float, float]:
        return shares[0] * (domain[0] - extent), shares[1] * (domain[1] - extent)

    def patch(at: tuple[float, float], span: float, place: int, times: tuple[float | None, ...], /) -> Patch:
        frame = Frame(
            side=side,
            view=view,
            place=place,
            width=span,
            origin=at if upright else None,
            elevation=math.degrees(shot.elevation),
            form=shot.form,
            rate=shot.rate if shot.seconds else None,
            resolution=wide,
            columns=wide,
            rows=wide,
            source_size=(wide, wide),
            bounds=(0, 0, wide, wide),
        )
        frames = (
            (msgspec.structs.replace(frame, channel=channel) for channel in Channel)
            if view is View.MAPS
            else (msgspec.structs.replace(frame, light=light, time=time) for time in times for light in active)
        )
        across = span if upright else extent
        return Patch(across=across, texels=round(wide * across / span), origin=at, frames=tuple(frames))

    draw = numpy.random.default_rng([seed, tuple(View).index(view)])
    places = tuple(origin((float(x), float(y))) for x, y in draw.random((shot.seeds, 2)))
    count = round(shot.seconds * shot.rate)
    match shot.closes:
        case _ if extent > min(domain) or (not active and view is not View.MAPS):
            return
        case _ if view is View.MAPS:
            yield patch(origin((0.5, 0.5)), extent, 0, (None,))
        case _ if not shot.seconds:
            yield from (patch(at, shot.across, index, (None,)) for index, at in enumerate(places, int(shot.seeds > 1)))
        case None:
            yield patch(places[0], shot.across, 0, tuple(index / shot.rate for index in range(count)))
        case end:

            def closing(index: int, /) -> Patch:
                span = shot.across * (end / shot.across) ** (index / (count - 1))
                shift = 0.5 * (extent - span)
                return patch((places[0][0] + shift, places[0][1] + shift), span, 0, (index / shot.rate,))

            yield from map(closing, range(count))


def windows(width: int, height: int, count: int, seed: int, /) -> Iterator[tuple[int, int, int]]:
    """Samples disjoint native squares on the grid that supports the largest crop."""
    grids = ((columns, math.ceil(count / columns)) for columns in range(1, count + 1))
    columns, rows = max(grids, key=lambda grid: min(width // grid[0], height // grid[1]))
    wide, high = width // columns, height // rows
    size = min(wide, high, CROP)
    draw = numpy.random.default_rng(seed)
    cells = draw.permutation(columns * rows)[:count]
    offsets = draw.integers((wide - size + 1, high - size + 1), size=(count, 2))
    return ((int(index % columns * wide + x), int(index // columns * high + y), size) for index, (x, y) in zip(cells, offsets, strict=True) if size > 0)


def beside(side: Side, span: float, texel: float, seed: int, /, *, lights: tuple[Light, ...], bounds: tuple[float, float] | None = None) -> Iterator[Patch]:
    """Yields a whole and separated neighborhoods within the physical domain."""
    wide = max(1, round(span / texel))
    domain = bounds or (span, span)
    start = ((domain[0] - span) / 2.0, (domain[1] - span) / 2.0)

    def shot(crop: int, light: Light, across: float, origin: tuple[float, float], pixels: int, /) -> Patch:
        frame = Frame(side=side, light=light, crop=crop, columns=pixels, rows=pixels, width=across, origin=origin, elevation=90.0, form=Form.PANEL, resolution=pixels)
        return Patch(across=across, texels=pixels, origin=origin, frames=(frame,))

    yield shot(0, lights[0], span, start, wide)
    step = span / wide
    yield from (
        shot(nth, light, size * step, (start[0] + x * step, start[1] + y * step), size)
        for nth, (light, (x, y, size)) in enumerate(zip(lights, windows(wide, wide, len(lights), seed), strict=False), 1)
    )


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ()
