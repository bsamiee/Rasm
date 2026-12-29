"""Light of a scene as a picture without a subject: setups, the ranges a seed draws them from, and those with the light of a photograph."""

from bisect import bisect
from functools import partial, reduce
from itertools import accumulate
import math
from typing import Annotated, Final, Self

from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting_design.looks import named_looks
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, Rgb
from rasm.rasters.files.buffers import fitted
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Finite, NonNegative, Unit
from rasm.records.structs import ArrayRecord

# --- [VALUES] ---------------------------------------------------------------------------

_SHARPNESS: Final = 2.0 ** numpy.arange(-3.0, 6.5, 0.5)
_GLARE: Final = 16.0
_LUMINANCE: Final = BT709_RGB_TO_XYZ[1]
_TRACE: Final = 0.02

# --- [TYPES] ----------------------------------------------------------------------------

type Range = tuple[Finite, Finite]

# --- [SETUPS]


class Gel(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Color a lamp takes from the gel before it, in linear Rec.709."""

    color: Rgb

    @classmethod
    def of(cls, light: NDArray[numpy.float64], /) -> tuple[Self, float]:
        """Returns the gel no brighter than white that lets a light through, white for none, and how bright the lamp behind it is."""
        most = float(light.max())
        red, green, blue = map(float, light / most) if most > 0.0 else (1.0, 1.0, 1.0)
        return cls(color=(red, green, blue)), most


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

    def transmission(self, height: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
        """Fraction of light passing the slats at signed heights in the picture."""
        phase = numpy.remainder(self.slats * height, 2.0)
        return numpy.where((self.slats == 0.0) | ((phase > 0.0) & (phase < 1.0)), 1.0, self.shade)


class Dapples(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Spots of light through leaves or off water, each spread what the last spot has over the first."""

    count: Annotated[int, msgspec.Meta(ge=0, le=256)]
    seed: Annotated[int, msgspec.Meta(ge=0, lt=2**32)]
    sharpness: NonNegative
    sharpness_spread: NonNegative
    intensity: NonNegative
    intensity_spread: NonNegative

    def scaled(self, factor: float, /) -> Self:
        """Scales the entire intensity range by the same exposure factor."""
        return msgspec.structs.replace(self, intensity=factor * self.intensity, intensity_spread=factor * self.intensity_spread)

    def highlights(self, gel: Gel, /) -> tuple[Highlight, ...]:
        """Returns its spots as lamps behind a gel."""
        drawn = ((drawn_words(self.seed, 4 * self.count) >> 8).reshape(-1, 4) * 2.0**-24).tolist()
        spots = (((2.0 * x - 1.0, 2.0 * y - 1.0), self.sharpness + sharp * self.sharpness_spread, self.intensity + bright * self.intensity_spread) for x, y, sharp, bright in drawn)
        return tuple(Highlight(center=center, sharpness=sharpness, intensity=intensity, gel=gel) for center, sharpness, intensity in spots)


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

    @staticmethod
    def fitted(plane: NDArray[numpy.float32], /, *, lamps: Annotated[int, msgspec.Meta(ge=0, le=16)] = 3) -> "Outcome[ReferenceLighting]":
        """Returns the even light of a picture and up to `lamps` that each change it by more than a trace: suns from the brightest, then the lamp that changes it most. An `ABSENT` fault is a picture that covers nothing.

        The picture is linear Rec.709 light of shape `(height, width, 3)`, or 4 with the coverage last and the light multiplied by it, as Blender and EXR hold it.
        """
        wide = plane.shape[1] >= plane.shape[0]
        return (
            fitted(numpy.ascontiguousarray(plane, dtype=numpy.float32), (96, 32) if wide else (32, 96), filtername="box")
            .filter_with(lambda swatch: swatch.shape[2] < 4 or bool((swatch[..., 3] > 0.0).any()), lambda _: Fault.of(Reason.ABSENT, "photograph", member="covered pixels"))
            .map(lambda swatch: _setup(swatch.astype(numpy.float64), lamps))
        )

    def plane(self, size: int, *, height: int | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Samples unclipped RGB at pixel centers, rows from the top, with a square extent by default."""
        rows = size if height is None else height
        return self.sample(((numpy.arange(size) + 0.5) / size)[None, :], ((rows - numpy.arange(rows) - 0.5) / rows)[:, None])

    def sample(self, u: NDArray[numpy.float64], v: NDArray[numpy.float64], /) -> Outcome[NDArray[numpy.float32]]:
        """Samples RGB at broadcastable normalized coordinates, with origin at the lower left."""
        xs, ys = 2.0 * u - 1.0, 2.0 * v - 1.0

        @numpy.errstate(over="ignore", under="ignore")
        def glow(x: float, y: float, sharpness: float) -> NDArray[numpy.float64]:
            return numpy.asarray(numpy.exp(-numpy.square((xs - x) * math.sqrt(sharpness))) * numpy.exp(-numpy.square((ys - y) * math.sqrt(sharpness))))

        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def formed() -> NDArray[numpy.float32]:
            reach, rim = numpy.hypot(xs, ys), self.rim
            lamps = (*self.highlights, *(() if self.dapples is None else self.dapples.highlights(self.tint)))
            even = self.level + numpy.maximum(self.gradient[0] * u + self.gradient[1] * v, 0.0)
            lit = sum((glow(*lamp.center, lamp.sharpness)[..., None] * lamp.intensity * lamp.gel.color for lamp in lamps), start=even[..., None] * self.tint.color)
            light = lit if self.blinds is None else lit * self.blinds.transmission(ys)[..., None]
            edge = 0.0 if rim is None else (rim.amount * numpy.where(reach > rim.radius, numpy.maximum(reach - rim.radius, 0.0) ** rim.falloff, 0.0))[..., None] * rim.gel.color
            return numpy.ascontiguousarray((light + edge) * (1.0 - self.vignette * numpy.minimum(numpy.square(reach), 1.0))[..., None], dtype=numpy.float32)

        return formed().map_error(partial(Fault.of, Reason.OUTSIDE, self, member="light float32 holds"))


# --- [DISTRIBUTIONS]


class HighlightArea(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Part of the frame a lamp falls in, from -1 to 1 across and up, its gels as likely as one another."""

    across: Range
    up: Range
    gels: Annotated[tuple[Gel, ...], msgspec.Meta(min_length=1)]


class HighlightSet(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Areas that hold a lamp in one picture, counted from 1, and the chance of this set against the others."""

    share: NonNegative
    areas: tuple[Annotated[int, msgspec.Meta(ge=1)], ...]


class ReferenceDistribution(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Ranges a seed draws a setup from, each a least and a most, and the chance of each part."""

    areas: tuple[HighlightArea, ...]
    sets: Annotated[tuple[HighlightSet, ...], msgspec.Meta(min_length=1)]
    tints: Annotated[tuple[Gel, ...], msgspec.Meta(min_length=1)]
    sharpness: Range
    intensity: Range
    level: Range
    gradient: Range
    rim: Range = (0.0, 0.0)
    vignette: Range = (0.0, 0.0)
    blinds: tuple[Blinds, ...] = ()
    dapples: tuple[Dapples, ...] = ()
    rim_chance: Unit = 0.0
    vignette_chance: Unit = 0.0
    blinds_chance: Unit = 0.0
    dapples_chance: Unit = 0.0

    def drawn(self, seed: int, /) -> ReferenceLighting:
        """Returns the setup of a seed. Each choice has a draw of its own, so a changed range leaves the others as they fell."""
        words = tuple(map(int, drawn_words(seed, 16 + 8 * max(len(row.areas) for row in self.sets))))

        def unit(place: int) -> float:
            return (words[place] >> 8) * 2.0**-24

        def within(limits: Range, place: int) -> float:
            return limits[0] + (limits[1] - limits[0]) * unit(place)

        def chosen[T](items: tuple[T, ...], place: int) -> T:
            return items[words[place] * len(items) >> 32]

        def lamp(area: HighlightArea, at: int) -> Highlight:
            center = within(area.across, at), within(area.up, at + 1)
            return Highlight(center=center, sharpness=within(self.sharpness, at + 2), intensity=within(self.intensity, at + 3), gel=chosen(area.gels, at + 4))

        shares = tuple(accumulate(row.share for row in self.sets))
        areas = self.sets[min(bisect(shares, unit(0) * shares[-1]), len(shares) - 1)].areas
        return ReferenceLighting(
            tint=chosen(self.tints, 1),
            level=within(self.level, 2),
            gradient=(within(self.gradient, 3), within(self.gradient, 4)),
            rim=msgspec.structs.replace(_RIM, amount=within(self.rim, 6)) if unit(5) < self.rim_chance else None,
            vignette=within(self.vignette, 8) if unit(7) < self.vignette_chance else 0.0,
            blinds=chosen(self.blinds, 10) if unit(9) < self.blinds_chance else None,
            dapples=msgspec.structs.replace(chosen(self.dapples, 12), seed=seed) if unit(11) < self.dapples_chance else None,
            highlights=tuple(lamp(self.areas[area - 1], 16 + 8 * index) for index, area in enumerate(areas)),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def drawn_words(seed: int, count: int, /) -> NDArray[numpy.uint32]:
    """Returns the first 32-bit words a seed draws, alike in every host that draws a setup."""

    def mixed(word: NDArray[numpy.uint32]) -> NDArray[numpy.uint32]:
        first = (word ^ word >> 16) * numpy.uint32(0x21F0AAAD)
        second = (first ^ first >> 15) * numpy.uint32(0x735A2D97)
        return numpy.asarray(second ^ second >> 15, dtype=numpy.uint32)

    return mixed(mixed(numpy.asarray([seed], dtype=numpy.uint32)) + numpy.arange(count, dtype=numpy.uint32))


# --- [PHOTOGRAPHS]


class _Fit(ArrayRecord, frozen=True, kw_only=True, eq=False):
    glows: tuple[tuple[int, int, int], ...]
    shares: NDArray[numpy.float64]
    left: NDArray[numpy.float64]
    error: float


def _setup(swatch: NDArray[numpy.float64], lamps: int, /) -> ReferenceLighting:
    rows, columns = swatch.shape[:2]
    covered = numpy.maximum(swatch[..., 3], 0.0) if swatch.shape[2] > 3 else numpy.ones((rows, columns))
    shone = numpy.divide(numpy.maximum(swatch[..., :3], 0.0), covered[..., None], out=numpy.zeros((rows, columns, 3)), where=covered[..., None] > 0.0)
    light = numpy.nan_to_num(shone, nan=0.0, posinf=float(numpy.finfo(numpy.float16).max))
    level, cover = light @ _LUMINANCE, float(covered.sum())
    usual = float((level * covered).sum()) / cover
    trace = _TRACE * usual * cover
    usual = reduce(lambda mean, _: float((numpy.minimum(level, _GLARE * mean) * covered).sum()) / cover, range(16), usual)
    held = numpy.minimum(1.0, _GLARE * usual / numpy.maximum(level, 2.0**-30))[..., None]
    glare, light = light * (1.0 - held), light * held
    weight = covered / numpy.square(numpy.minimum(level, _GLARE * usual) + max(usual, 2.0**-30))
    whole = float(weight.sum())
    xs, ys = (2.0 * numpy.arange(columns) + 1.0) / columns - 1.0, 1.0 - (2.0 * numpy.arange(rows) + 1.0) / rows
    down, across = (numpy.exp(-_SHARPNESS[:, None, None] * numpy.square(places[:, None] - places)) for places in (ys, xs))

    def suns(places: NDArray[numpy.float64], shone: NDArray[numpy.float64], count: int) -> tuple[Highlight, ...]:
        if not (count and shone.size):
            return ()
        levels = shone @ _LUMINANCE
        near = numpy.square(places - places[levels.argmax()]).sum(axis=1) < 0.09
        total = float(levels[near].sum())
        if total <= trace:
            return suns(places[~near], shone[~near], count)
        x, y = map(float, levels[near] @ places[near] / total)
        spread = float(levels[near] @ numpy.square(places[near] - (x, y)).sum(axis=1)) / total
        sharpness = 1.0 / max(spread, 1.0 / float(_SHARPNESS[-1]))
        glow = numpy.outer(numpy.exp(-sharpness * numpy.square(ys - y)), numpy.exp(-sharpness * numpy.square(xs - x)))
        gel, intensity = Gel.of(shone[near].sum(axis=0) / float((glow * covered).sum()))
        return (Highlight(center=(x, y), sharpness=sharpness, intensity=intensity, gel=gel), *suns(places[~near], shone[~near], count - 1))

    def seen(rising: NDArray[numpy.float64], plane: NDArray[numpy.float64], crossing: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        return numpy.asarray(rising.transpose(0, 2, 1) @ plane @ crossing)

    power = numpy.maximum(seen(numpy.square(down), weight, numpy.square(across)) - numpy.square(seen(down, weight, across)) / whole, 1e-6 * whole)

    def solved(*glows: tuple[int, int, int]) -> _Fit:
        shapes = numpy.stack((numpy.ones((rows, columns)), *(numpy.outer(down[scale, :, row], across[scale, :, column]) for scale, row, column in glows)))
        weighted = shapes * weight
        shared = numpy.einsum("aij,bij->ab", weighted, shapes)
        regularized = shared + 1e-9 * shared[0, 0] * numpy.eye(len(shapes))
        shares = numpy.stack([_shared(regularized, held) for held in numpy.einsum("aij,ijc->ca", weighted, light)], axis=-1)
        left = light - numpy.einsum("aij,ac->ijc", shapes, shares)
        return _Fit(glows=glows, shares=shares, left=left, error=float((weight[..., None] * numpy.square(left)).sum()))

    def brightest(fit: _Fit) -> tuple[int, int, int]:
        gain = sum(numpy.square(numpy.maximum(seen(down, fit.left[..., lane] * weight, across), 0.0)) for lane in range(3)) / power
        scale, row, column = numpy.unravel_index(int(numpy.argmax(gain)), power.shape)
        return int(scale), int(row), int(column)

    def refit(fit: _Fit, lamp: int) -> _Fit:
        first, last = fit.glows[:lamp], fit.glows[lamp + 1 :]
        return solved(*first, brightest(solved(*first, *last)), *last)

    def settled(fit: _Fit, passes: int = 4) -> _Fit:
        found = reduce(refit, range(len(fit.glows)), fit)
        return found if passes == 1 or found.glows == fit.glows else settled(found, passes - 1)

    outshining = numpy.nonzero((glare @ _LUMINANCE) * covered)
    found_suns = suns(numpy.stack((xs[outshining[1]], ys[outshining[0]]), axis=1), (glare * covered[..., None])[outshining], lamps)
    start = solved()

    def improved(fit: _Fit) -> _Fit:
        if not fit.error or len(fit.glows) + len(found_suns) >= lamps:
            return fit
        found = settled(solved(*fit.glows, brightest(fit)))
        return improved(found) if fit.error - found.error > _TRACE * start.error else fit

    fit = improved(start)
    (tint, even), *lit = map(Gel.of, fit.shares)
    glows = (
        Highlight(center=(float(xs[column]), float(ys[row])), sharpness=float(_SHARPNESS[scale]), intensity=intensity, gel=gel)
        for (scale, row, column), (gel, intensity) in zip(fit.glows, lit, strict=True)
        if intensity > 0.0
    )
    return ReferenceLighting(tint=tint, level=even, highlights=(*found_suns, *glows))


def _shared(shared: NDArray[numpy.float64], held: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
    """Solves the share of each shape, dropping the most negative until none is."""
    kept = numpy.arange(held.size)
    while (found := numpy.linalg.solve(shared[numpy.ix_(kept, kept)], held[kept])).min() < 0.0 and kept.size > 1:
        kept = numpy.delete(kept, found.argmin())
    shares = numpy.zeros_like(held)
    shares[kept] = numpy.maximum(found, 0.0)
    return shares


# --- [COMPOSITION] ----------------------------------------------------------------------

_RIM: Final = next(iter(named_looks("shading_light_rim", lambda look: msgspec.convert(look, Rim)).values()))

GELS: Final = named_looks("shading_light_gel", lambda look: msgspec.convert(look, Gel))
DISTRIBUTIONS: Final = named_looks("shading_light_rig_distribution", lambda look: msgspec.convert(look, ReferenceDistribution))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DISTRIBUTIONS", "GELS", "Blinds", "Dapples", "Gel", "Highlight", "HighlightArea", "HighlightSet", "ReferenceDistribution", "ReferenceLighting", "Rim"]
