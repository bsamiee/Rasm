"""Light of a scene as a picture without a subject, in the form every host saves."""

from functools import partial
import math
from typing import Annotated

from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting_design.errors import LightingReason
from rasm.rasters.color.colorimetry import Rgb
from rasm.records.faults import Fault, Outcome
from rasm.records.fields import Finite, NonNegative, Unit

# --- [TYPES] ----------------------------------------------------------------------------

type Seed = Annotated[int, msgspec.Meta(ge=0, lt=2**32)]


class Gel(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Color a lamp takes from the gel before it, in linear Rec.709."""

    color: Rgb


class Highlight(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Glow of one lamp, its center from -1 at the left and lower edges of the frame to 1 at the right and upper."""

    center: tuple[Finite, Finite]
    sharpness: NonNegative
    intensity: NonNegative
    gel: Gel


class Rim(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Glow that rises toward the edges from a distance to the middle, 1 at the nearest edge."""

    amount: NonNegative
    radius: Annotated[float, msgspec.Meta(ge=0.0, le=1.5)]
    falloff: NonNegative
    gel: Gel


class Blinds(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Shadows of the slats of a blind, with the light left behind a slat."""

    slats: NonNegative
    shade: Unit


class Dapples(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Spots of light through leaves or off water, each spread what the last spot has over the first."""

    count: Annotated[int, msgspec.Meta(ge=0, le=256)]
    seed: Seed
    sharpness: NonNegative
    sharpness_spread: NonNegative
    intensity: NonNegative
    intensity_spread: NonNegative


class ReferenceLighting(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Even light, its slope and vignette, and the lamps, rim, blinds and dapples over them."""

    tint: Gel
    level: NonNegative = 0.0
    gradient: tuple[Finite, Finite] = (0.0, 0.0)
    vignette: Unit = 0.0
    rim: Rim | None = None
    blinds: Blinds | None = None
    dapples: Dapples | None = None
    highlights: tuple[Highlight, ...] = ()

    def plane(self, size: int, *, height: int | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Samples unclipped RGB at pixel centers, with a square extent by default."""
        rows = size if height is None else height
        across = ((2.0 * numpy.arange(size, dtype=numpy.float64) + 1.0 - size) / size)[None, :]
        centers = (rows - 2.0 * numpy.arange(rows, dtype=numpy.float64) - 1.0)[:, None]
        return self._sample(across, centers / rows, (rows, centers))

    def sample(self, u: NDArray[numpy.float64], v: NDArray[numpy.float64], /) -> Outcome[NDArray[numpy.float32]]:
        """Samples RGB at broadcastable normalized coordinates, with origin at the lower left."""
        return self._sample(2.0 * u - 1.0, 2.0 * v - 1.0)

    def _sample(self, xs: NDArray[numpy.float64], ys: NDArray[numpy.float64], grid: tuple[int, NDArray[numpy.float64]] | None = None, /) -> Outcome[NDArray[numpy.float32]]:
        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def formed() -> NDArray[numpy.float32]:
            @numpy.errstate(over="ignore", under="ignore")
            def glow(x: float, y: float, sharpness: float) -> NDArray[numpy.float64]:
                spread = math.sqrt(sharpness)
                return numpy.asarray(numpy.exp(-numpy.square((xs - x) * spread)) * numpy.exp(-numpy.square((ys - y) * spread)))

            def dappled(spots: Dapples) -> NDArray[numpy.float64]:
                drawn = (drawn_words(spots.seed, 4 * spots.count) >> 8).reshape(-1, 4) * 2.0**-24
                return sum(
                    (
                        (spots.intensity + intensity * spots.intensity_spread) * glow(2.0 * x - 1.0, 2.0 * y - 1.0, spots.sharpness + sharpness * spots.sharpness_spread)
                        for x, y, sharpness, intensity in drawn
                    ),
                    start=numpy.zeros(numpy.broadcast_shapes(xs.shape, ys.shape)),
                )

            def shadow(blinds: Blinds) -> NDArray[numpy.float64]:
                if grid is None:
                    phase = blinds.slats * ys
                else:
                    rows, centers = grid
                    phase = (numpy.remainder(blinds.slats, 2.0 * rows) / rows) * centers
                period = numpy.remainder(phase, 2.0)
                return numpy.asarray(blinds.shade + (1.0 - blinds.shade) * ((period > 0.0) & (period < 1.0)))[..., None]

            reach = numpy.hypot(xs, ys)
            even = self.level + numpy.maximum((self.gradient[0] * (xs + 1.0) + self.gradient[1] * (ys + 1.0)) / 2.0, 0.0) + (0.0 if self.dapples is None else dappled(self.dapples))
            lit = sum((glow(*lamp.center, lamp.sharpness)[..., None] * lamp.intensity * lamp.gel.color for lamp in self.highlights), start=even[..., None] * self.tint.color)
            shaded = lit * shadow(self.blinds) if self.blinds is not None and self.blinds.slats else lit
            rim = self.rim
            edged = shaded + (rim.amount * numpy.where(reach > rim.radius, numpy.maximum(reach - rim.radius, 0.0) ** rim.falloff, 0.0))[..., None] * rim.gel.color if rim is not None else shaded
            return numpy.ascontiguousarray(edged * (1.0 - self.vignette * numpy.minimum(numpy.square(reach), 1.0))[..., None], dtype=numpy.float32)

        return formed().map_error(partial(Fault.of, LightingReason.OVERFLOW, self, member="float32 radiance"))


# --- [OPERATIONS] -----------------------------------------------------------------------


def drawn_words(seed: int, count: int, /) -> NDArray[numpy.uint32]:
    """Returns the first 32-bit words a seed draws, alike in every host that draws a setup."""

    def mixed(word: NDArray[numpy.uint32]) -> NDArray[numpy.uint32]:
        first = (word ^ word >> 16) * numpy.uint32(0x21F0AAAD)
        second = (first ^ first >> 15) * numpy.uint32(0x735A2D97)
        return numpy.asarray(second ^ second >> 15, dtype=numpy.uint32)

    return mixed(mixed(numpy.asarray([seed], dtype=numpy.uint32)) + numpy.arange(count, dtype=numpy.uint32))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Blinds", "Dapples", "Gel", "Highlight", "ReferenceLighting", "Rim"]
