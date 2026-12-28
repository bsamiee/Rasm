"""Physical surface regions placed on a material or sheet for rendering."""

from collections.abc import Iterable, Iterator, Mapping
import copy
from itertools import chain, cycle
import math
from typing import Final

import msgspec
import numpy

from rasm.mahak.rubric.attributes import CONTEST_PAIRS
from rasm.mahak.views.frames import Conditions, Factor, Frame, Side, standard_frames, STANDARD_LIGHTS, view_conditions
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import group_tracks, sample_clip_frames, sample_crop_boxes
from rasm.mahak.views.shots import SCALE_SPAN, View
from rasm.records.iterables import grouped, reachable

# --- [VALUES] ---------------------------------------------------------------------------

_VIEW_OFFSETS: Final[Mapping[View | None, tuple[float, float]]] = {
    view: (sum(other.shot.width for other in View if (other.shot.width, other) < (view.shot.width, view)), view.shot.width) for view in View if view.shot.width
}

# --- [TYPES] ----------------------------------------------------------------------------


class SurfaceRegion(msgspec.Struct, frozen=True, kw_only=True):
    """Rectangular surface region in meters with its texel pitch, extent, origin, camera target, and frames."""

    pitch: float
    texels: tuple[int, int]
    origin: tuple[float, float]
    target: tuple[float, float]
    frames: tuple[Frame, ...]

    @property
    def size(self) -> tuple[float, float]:
        """Physical width and height in meters."""
        return self.pitch * self.texels[0], self.pitch * self.texels[1]

    def overlaps(self, other: "SurfaceRegion", /) -> bool:
        """Whether this region shares surface area with `other`."""
        spans = zip(self.origin, self.size, other.origin, other.size, strict=True)
        return all(max(own, opposite) + 0.5 * min(self.pitch, other.pitch) < min(own + span, opposite + reach) for own, span, opposite, reach in spans)


# --- [OPERATIONS] -----------------------------------------------------------------------


def plan_regions(
    side: Side,
    views: tuple[View, ...],
    seed: int,
    /,
    *,
    lights: tuple[Conditions, ...] = STANDARD_LIGHTS,
    bounds: tuple[float, float] | None = None,
    texel: float = 0.0,
    thickness: float | None = None,
    pixels: int | None = None,
    opposite: tuple[Frame, ...] = (),
    piece: tuple[int, int] = (0, 1),
) -> tuple[SurfaceRegion, ...]:
    """Plans surface regions matching `opposite` frames, standard views, and contest squares."""
    (at, pieces), named, places = piece, {held.light: held for held in lights}, {place: rank for rank, place in enumerate(sorted({frame.place for frame in opposite}))}

    def default_light(frame: Frame, /) -> Frame:
        if {Factor.LIGHT, Factor.LAMPS} <= frame.unknown:
            first = next(named[light] for light in chain(frame.shot.lights, named) if light in named)
            return frame.with_rig(first.lighting)
        return frame

    def follow(frame: Frame, /) -> Frame:
        reduced = min(1.0, (pixels or 8192) / max(frame.size))
        columns, rows = (max(1, round(count * reduced)) for count in frame.size)
        unknown = frame.unknown.intersection((Factor.WIDTH, Factor.LIGHT, Factor.THICKNESS, Factor.CADENCE))
        return copy.replace(frame, side=side, source="", content="", specimen="", columns=columns, rows=rows, unknown=unknown, estimated=frozenset[Factor](), gray=None)

    def contest_squares(across: tuple[float, float], /) -> Iterator[Frame]:
        shades = view_conditions(View.WALL, lights) or lights
        size = max(1, round(min(across) / texel))
        step = min(across) / size
        left, top = ((length - min(across)) / 2.0 for length in across)
        squares = zip(((0, 0, size), *sample_crop_boxes(size, size, CONTEST_PAIRS, seed)), chain(shades[:1], cycle(shades)), strict=False)
        for nth, ((x, y, count), shade) in enumerate(squares):
            corner = left + x * step, top + y * step
            yield Frame(side=side, light=shade.light, rig=shade.lighting, crop=nth, columns=count, rows=count, width=count * step, origin=corner, unknown=frozenset((Factor.THICKNESS,)))

    squares = tuple(contest_squares(bounds)) if not opposite and bounds is not None and texel > 0.0 else ()
    plain = standard_frames(side, views, lights, thickness=thickness, pixels=pixels)
    match opposite, squares:
        case (_, *_), _:
            asked = (frame for frame in opposite if places[frame.place] % pieces == at)
        case _, (_, *_):
            asked = (frame for frame in plain if frame.place % pieces == at)
        case _:
            asked = (copy.replace(frame, place=frame.place * pieces + at) for frame in plain)
    refused = frozenset(Light).difference(named)
    shown = group_tracks(default_light(frame) for frame in asked if (frame.view is None or frame.view in views) and frame.light not in refused)
    frames = (follow(frame) for track in shown for frame in sample_clip_frames(track))
    shared = (*place_regions(squares[:1], seed, bounds=bounds, sample="whole"), *place_regions(squares[1:], seed, bounds=bounds, sample="square"))
    return (*shared[at::pieces], *place_regions(frames, seed, bounds=bounds))


def place_regions(frames: Iterable[Frame], seed: int, /, *, bounds: tuple[float, float] | None = None, sample: str = "place") -> Iterator[SurfaceRegion]:
    """Places views onto bounded or unbounded surface regions and tags overlapping regions with one specimen name."""

    def size_frame(frame: Frame, /) -> Iterator[Frame]:
        known, whole = Factor.WIDTH not in frame.unknown, tuple(frame.shot.sheet_repeats * length for length in bounds or ())
        match whole:
            case (across, down) if across > 0.0:
                pitch, room = (frame.width / frame.columns, frame.extent) if known else (max(whole) / max(frame.size), whole)
                wide, high = min(across, room[0]), min(down, room[1])
                held = copy.replace(frame, width=wide, columns=max(1, round(wide / pitch)), rows=max(1, round(high / pitch)), unknown=frame.unknown - {Factor.WIDTH})
            case _ if known:
                held = frame
            case _:
                return
        yield held if (held.distance, held.pitch) != (None, None) else copy.replace(held, distance=held.form.distance_factor * max(held.extent))

    def field(view: View | None, place: int, size: tuple[float, float], /) -> tuple[tuple[float, float], tuple[float, float]]:
        if bounds is not None:
            return (0.0, 0.0), bounds
        half = math.pow(10.0, 0.5 * math.ceil(2.0 * math.log10(max(size))))
        left, scale = _VIEW_OFFSETS.get(view, (0.5 * half, half))
        broad, deep = 8.0 * max(scale, size[0] / 4.0), 8.0 * max(scale, size[1] / 2.0)
        return (8.0 * left, place * deep), (broad - size[0], deep - size[1])

    def regions_at(view: View | None, place: int, held: tuple[Frame, ...], /) -> Iterator[SurfaceRegion]:
        whole = held[0].shot.sheet_repeats > 0
        left, far, right, near = (max(lengths) for lengths in zip(*(frame.footprint for frame in held), strict=True))
        size = left + right, far + near
        corners, domain = field(view, place, size)
        share = min(domain[0] / size[0], domain[1] / size[1])
        if share < 1.0 and not whole:
            fitting = share * (1.0 - 1e-9)
            narrower = (copy.replace(frame, width=fitting * frame.width, distance=frame.distance and fitting * frame.distance) for frame in held)
            yield from regions_at(view, place, tuple(narrower)) if share * SCALE_SPAN >= 1.0 else ()
            return
        start = numpy.random.default_rng([seed, (*View, None).index(view)]).random(2)
        shares = numpy.full(2, 0.5) if whole else numpy.modf(start + place * numpy.array((0.7548776662466927, 0.5698402909980532)))[0]
        across, down = numpy.sum((corners, shares * numpy.maximum(numpy.subtract(domain, size), 0.0), (left, far)), axis=0).tolist()

        def corner(frame: Frame, /) -> tuple[float, float]:
            west, beyond, east, before = frame.footprint
            match frame.origin, bounds:
                case (x, y), (wide, high) if not whole and 0.0 <= x <= wide - west - east + 1e-9 and 0.0 <= y <= high - beyond - before + 1e-9:
                    return x, y
                case _:
                    return across - west, down - beyond

        served = grouped(
            ((corner(frame), frame.footprint, frame.width / frame.columns, frame.elevation, frame.distance, frame.form, frame.slope, frame.thickness, frame.backdrop), frame) for frame in held
        )
        for (at, (west, beyond, east, before), pitch, *_), group in served.items():
            yield SurfaceRegion(
                pitch=pitch,
                texels=(round((west + east) / pitch), round((beyond + before) / pitch)),
                origin=at,
                target=(west, beyond),
                frames=tuple(copy.replace(frame, origin=None if frame.pitch is None else at) for frame in group),
            )

    places = grouped(((frame.view, frame.place), own) for frame in frames for own in size_frame(frame))
    held = tuple(region for (view, place), group in places.items() for region in regions_at(view, place, group))
    specimens = dict[SurfaceRegion, str]()
    for first, region in enumerate(held, 1):
        if region not in specimens:
            joined = reachable((region,), lambda own: filter(own.overlaps, held))
            specimens.update(dict.fromkeys(joined, f"{sample} {first}"))
        yield copy.replace(region, frames=tuple(copy.replace(frame, specimen=specimens[region]) for frame in region.frames))
