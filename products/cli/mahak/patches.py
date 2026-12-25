"""Patches: the squares of a surface the views of a kit are drawn from, each with the frames it gives, planned here and drawn by the scene inside a sandbox."""

from collections.abc import Iterator, Mapping
from enum import auto, StrEnum
import math
from typing import Final

import msgspec
import numpy

from rasm.mahak.grading import Channel, CROP, Form, Light, Shot, STILL, View

# --- [VALUES] ---------------------------------------------------------------------------

READER: Final = 2000
MOMENTS: Final = 8
SAMPLES: Final = 64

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
    view: View | None = None
    light: Light | None = None
    channel: Channel | None = None
    crop: int = 0
    place: int = 0
    time: float | None = None
    columns: int = 0
    width: float | None = None

    @property
    def file(self) -> str:
        """Name of the picture inside its kit."""
        numbered = ((name, count) for name, count in (("crop", self.crop), ("place", self.place)) if count)
        words = (self.side, self.view, self.light, self.channel, *(f"{name}{count}" for name, count in numbered), None if self.time is None else f"{self.time:.3f}s")
        return f"{'-'.join(filter(None, words))}.png"


class Render(msgspec.Struct, frozen=True, kw_only=True):
    """One frame of a patch: the meters and pixels its whole still spans and the square of that still it shows, by its left, its low edge and its side in shares."""

    frame: Frame
    across: float
    pixels: int
    window: tuple[float, float, float] = (0.0, 0.0, 1.0)

    @property
    def shot(self) -> Shot:
        """Camera and lamps of the view, straight in front where the frame stands beside a reference."""
        return (self.frame.view or View.ARM).shot

    @property
    def reduced(self) -> bool:
        """Whether the frame is a whole made smaller to reach a judge, which serves the first impression alone."""
        return self.frame.view is not None and not self.frame.crop and self.shot.pixels > READER

    @property
    def samples(self) -> int:
        """Paths traced a pixel."""
        return SAMPLES // 2 if self.reduced else SAMPLES


class Patch(msgspec.Struct, frozen=True, kw_only=True):
    """One square of a surface: its meters across, its corner in the material, its texels and the frames drawn of it."""

    across: float
    texels: int
    origin: tuple[float, float]
    renders: tuple[Render, ...]
    form: Form = Form.PANEL

    @property
    def jobs(self) -> tuple["Patch", ...]:
        """The patch once for each whole still it shows, as each takes a sandbox longer than forming the patch again, or as it is."""
        lit, maps = ([render for render in self.renders if (render.frame.light is None) is unlit] for unlit in (False, True))
        parts = tuple(msgspec.structs.replace(self, renders=(render, *(maps if render is lit[0] else ()))) for render in lit)
        return parts if any(render.reduced for render in lit) else (self,)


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
    motion: Mapping[str, float] = {}


# --- [OPERATIONS] -----------------------------------------------------------------------


def moments(seconds: float, rate: int, /) -> Iterator[tuple[float, float]]:
    """Yields times spread over a film from its first frame to its last, each with the frame after it."""
    return ((start, start + 1.0 / rate) for start in numpy.linspace(0.0, seconds - 1.0 / rate, MOMENTS).tolist())


def viewed(side: Side, view: View, seed: int, /, *, lights: frozenset[Light], pixels: int | None = None) -> Iterator[Patch]:
    """Yields the patches of one view, each a job of its own.

    Views from the front are the whole beside crops at full size, each evaluated at its own texel size
    at a place drawn by seed. Views along the plane and of a body show crops of one still. Films give
    pairs of frames, `kin` one whole a place, and `arm` the maps it is lit from.
    """
    shot, draw = view.shot, numpy.random.default_rng([seed, tuple(View).index(view)])
    still, upright = pixels if pixels is not None and shot.pixels == STILL else shot.pixels, shot.elevation >= math.pi / 2.0
    whole, share, span = still if still <= READER else still // 2, CROP / still, shot.across * CROP / still
    corners = draw.uniform(1.0, 9.0, (shot.seeds, 2)).tolist()

    def lit(frame: Frame, across: float, wide: int, window: tuple[float, float, float] = (0.0, 0.0, 1.0)) -> tuple[Render, ...]:
        return tuple(Render(frame=msgspec.structs.replace(frame, light=light), across=across, pixels=wide, window=window) for light in shot.lights if light in lights)

    def tilted(origin: tuple[float, float], renders: tuple[Render, ...]) -> Patch:
        return Patch(across=2.0 * shot.across, texels=whole, origin=origin, renders=renders, form=shot.form)

    if not shot.lights:
        return
    if shot.seconds > 0.0:
        closing = (shot.closes or shot.across) / shot.across
        for times in moments(shot.seconds, shot.rate):
            spans = {time: shot.across * closing ** (time / shot.seconds) for time in times}
            frames = (render for time, wide in spans.items() for render in lit(Frame(side=side, view=view, time=time, columns=still, width=wide), wide, still))
            yield Patch(across=spans[times[0]], texels=still, origin=corners[0], renders=tuple(frames))
        return
    for place, corner in enumerate(corners, 1):
        first = Frame(side=side, view=view, place=place * (shot.seeds > 1), columns=whole, width=shot.across)
        maps = (Render(frame=msgspec.structs.replace(first, view=View.MAPS, channel=channel), across=shot.across, pixels=whole) for channel in Channel if view is View.ARM)
        yield Patch(across=shot.across, texels=whole, origin=corner, renders=(*lit(first, shot.across, whole), *maps)) if upright else tilted(corner, lit(first, shot.across, whole))
    for crop, (left, low) in enumerate(draw.random((4 * (still > READER), 2)).tolist(), 1):
        frame, (x, y) = Frame(side=side, view=view, crop=crop, columns=CROP, width=span), corners[0]
        window = (0.1 + (0.8 - share) * left, 0.35 + (0.3 - share / 2.0) * low, share)
        yield (
            Patch(across=span, texels=CROP, origin=(x + left * (shot.across - span), y + low * (shot.across - span)), renders=lit(frame, span, CROP))
            if upright
            else tilted((x, y), lit(frame, shot.across, still, window))
        )


def beside(side: Side, span: float, texel: float, seed: int, /, *, lights: tuple[Light, ...]) -> Iterator[Patch]:
    """Yields what stands beside a reference of `span` meters at its own `texel` meters a pixel: the whole, then a crop for each of the `lights` at places drawn by seed."""
    size, wide = min(span, CROP * texel), min(STILL // 2, max(CROP, round(span / texel)))
    yield spotted(side, span, (0.5, 0.5), span, wide, 0, lights[0])
    yield from (
        spotted(side, span, at, size, CROP, nth, light) for nth, (light, at) in enumerate(zip(lights, numpy.random.default_rng([seed, len(View)]).random((len(lights), 2)).tolist(), strict=True), 1)
    )


def spotted(side: Side, span: float, at: tuple[float, float], size: float, pixels: int, crop: int, light: Light, view: View | None = None, /) -> Patch:
    """Returns the frame of `size` meters around a spot of that whole, `at` in shares from its top left."""
    frame, corner = Frame(side=side, view=view, light=light, crop=crop, columns=pixels, width=size), 0.0 if side is Side.REFERENCE else 4.0
    left, top = (corner + min(max(share * span - 0.5 * size, 0.0), span - size) for share in at)
    return Patch(across=size, texels=pixels, origin=(left, top), renders=(Render(frame=frame, across=size, pixels=pixels),))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MOMENTS", "READER", "Facts", "Frame", "Job", "Patch", "Relief", "Render", "Side", "beside", "moments", "spotted", "viewed"]
