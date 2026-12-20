"""Synthesis of editable scene-linear reference images."""

from functools import partial
import math
from typing import Annotated, Self

from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting.errors import LightingReason
from rasm.lighting.references.distributions import DRAWS, Gel, ReferenceDistribution
from rasm.rasters.color.colorimetry import Rgb
from rasm.rasters.sampling.tiles import rng, Seed, SEED_BOUND
from rasm.records.faults import Fault, Outcome
from rasm.records.fields import Finite, NonNegative, Unit
from rasm.records.stores import content_hash

# --- [MODELS] --------------------------------------------------------------------------


class Highlight(msgspec.Struct, frozen=True, kw_only=True):
    """Colored Gaussian glow."""

    position: tuple[Finite, Finite] = (0.5, 0.5)
    sharpness: NonNegative = 1.2
    intensity: NonNegative = 0.8
    color: Rgb = Gel.NEUTRAL.value


class Dapple(msgspec.Struct, frozen=True, kw_only=True):
    """Seeded random spots, each spread the variation above its base."""

    count: Annotated[int, msgspec.Meta(ge=0)] = 12
    sharpness: NonNegative = 8.0
    intensity: NonNegative = 0.3
    sharpness_spread: NonNegative = 14.0
    intensity_spread: NonNegative = 0.5
    seed: Seed = 0


class Blinds(msgspec.Struct, frozen=True, kw_only=True):
    """Horizontal slat shadows."""

    cycles: NonNegative = 6.0
    shade: Unit = 0.45


class Rim(msgspec.Struct, frozen=True, kw_only=True):
    """Colored glow rising toward edges."""

    amount: NonNegative = 0.6
    color: Rgb = Gel.NEUTRAL.value
    radius: Annotated[float, msgspec.Meta(ge=0.0, le=math.sqrt(2.0))] = 0.5
    falloff: NonNegative = 1.4


class ReferenceImage(msgspec.Struct, frozen=True, kw_only=True):
    """Scene-linear lighting reference image."""

    # --- [STATE]

    tint: Rgb = Gel.NEUTRAL.value
    level: NonNegative = 0.08
    gradient: tuple[Finite, Finite] = (0.0, 0.0)
    highlights: tuple[Highlight, ...] = ()
    dapple: Dapple | None = None
    blinds: Blinds | None = None
    rim: Rim | None = None
    vignette: Unit = 0.0

    # --- [DISTRIBUTIONS]

    @classmethod
    def drawn(cls, distribution: ReferenceDistribution, seed: int) -> Self:
        """Draws editable reference from distribution and seed."""
        generator = rng(content_hash(ReferenceDistribution), seed, int(distribution))
        draw = DRAWS[distribution]

        def chosen[T](items: tuple[T, ...]) -> T:
            return items[int(generator.integers(len(items)))]

        highlights = tuple(
            Highlight(position=position, sharpness=generator.uniform(*draw.sharpness), intensity=generator.uniform(*draw.intensity), color=color)
            for position, color in draw.placement(generator, draw.colors)
        )
        rim_on, vignette_on = generator.random() < draw.rim_chance, generator.random() < draw.vignette_chance
        stripes, dapple_count = chosen(draw.cycles), chosen(draw.dapples)
        return cls(
            tint=chosen(draw.colors if draw.tints is None else draw.tints),
            level=generator.uniform(*draw.level),
            gradient=(generator.uniform(*draw.gradient), generator.uniform(*draw.gradient)),
            highlights=highlights,
            rim=Rim(amount=generator.uniform(0.0, draw.rim_amount)) if rim_on else None,
            vignette=generator.uniform(*draw.vignette) if vignette_on else 0.0,
            blinds=Blinds(cycles=stripes) if stripes > 0.0 else None,
            dapple=Dapple(count=dapple_count, seed=int(generator.integers(SEED_BOUND + 1))) if dapple_count > 0 else None,
        )

    # --- [DRAWING]

    def plane(self, size: int) -> Outcome[NDArray[numpy.float32]]:
        """Returns unclipped float32 RGB of square image."""

        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def formed() -> NDArray[numpy.float32]:
            @numpy.errstate(over="ignore", under="ignore")
            def glow(x: float, y: float, spread: float) -> NDArray[numpy.float64]:
                horizontal = numpy.exp(-4.0 * numpy.square((across - x) * spread))
                vertical = numpy.exp(-4.0 * numpy.square((along - y) * spread))
                return numpy.asarray(horizontal * vertical, dtype=numpy.float64)

            centers = (numpy.arange(size, dtype=numpy.float64) + 0.5 - size / 2.0) / (size / 2.0)
            xs, ys = numpy.meshgrid(centers, -centers, sparse=True)
            across, along = (xs + 1.0) / 2.0, (ys + 1.0) / 2.0
            reach, tint = numpy.hypot(xs, ys), numpy.array(self.tint)
            lit = self.level * tint + numpy.maximum(self.gradient[0] * across + self.gradient[1] * along, 0.0)[..., None] * tint
            highlights = (glow(*spot.position, math.sqrt(spot.sharpness))[..., None] * spot.intensity * spot.color for spot in self.highlights)
            dapples = (
                dapple.intensity * envelope * tint + float(intensity) * dapple.intensity_spread * envelope * tint
                for dapple in (self.dapple,)
                if dapple is not None
                for x, y, sharpness, intensity in rng(content_hash(Dapple), dapple.seed).random((dapple.count, 4))
                for envelope in (glow(x, y, math.hypot(math.sqrt(dapple.sharpness), math.sqrt(sharpness * dapple.sharpness_spread)))[..., None],)
            )

            def shadow(blinds: Blinds) -> NDArray[numpy.float64]:
                rows = size - 2.0 * numpy.arange(size) - 1.0
                phase = numpy.remainder((numpy.remainder(blinds.cycles, 2.0 * size) / size) * rows, 2.0)
                return numpy.asarray(blinds.shade + (1.0 - blinds.shade) * ((phase > 0.0) & (phase < 1.0)), dtype=numpy.float64).reshape(-1, 1, 1)

            rim = self.rim
            direct = sum(dapples, start=sum(highlights, start=lit))
            shaded = direct * shadow(self.blinds) if self.blinds is not None else direct
            edged = shaded + (numpy.maximum(reach - rim.radius, 0.0) ** rim.falloff * rim.amount)[..., None] * rim.color if rim is not None and rim.amount else shaded
            return numpy.ascontiguousarray(edged * (1.0 - self.vignette * numpy.minimum(numpy.square(reach), 1.0))[..., None], dtype=numpy.float32)

        return formed().map_error(partial(Fault.of, LightingReason.OVERFLOW, self, member="float32 radiance"))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["Blinds", "Dapple", "Highlight", "ReferenceImage", "Rim"]
