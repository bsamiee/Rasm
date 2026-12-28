"""Setups with the light of a photograph."""

from itertools import starmap
from typing import Annotated, Final

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting_design.references.setups import Gel, Highlight, ReferenceLighting
from rasm.rasters.files.buffers import fitted
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_SHARPNESS: Final = 2.0 ** numpy.arange(-3.0, 6.5, 0.5)
_BRIGHTEST: Final = float(numpy.finfo(numpy.float16).max)
_GLARE: Final = 16.0
_LUMINANCE: Final = (0.2126, 0.7152, 0.0722)
_REACH: Final = 0.3
_SETTLING: Final = 16
_SWEEPS: Final = 4
_TRACE: Final = 0.02

# --- [TYPES] ----------------------------------------------------------------------------

type _Glow = tuple[int, int, int]


class _Fit(msgspec.Struct, frozen=True):
    glows: tuple[_Glow, ...]
    shares: NDArray[numpy.float64]
    left: NDArray[numpy.float64]
    error: float


# --- [OPERATIONS] -----------------------------------------------------------------------


def fitted_lighting(plane: NDArray[numpy.float32], /, *, lamps: Annotated[int, msgspec.Meta(ge=0, le=16)] = 3) -> Outcome[ReferenceLighting]:
    """Finds the even light of a picture, and as many lamps as change it by more than a trace.

    A sun or a bare bulb outshines the rest too far to be fitted with it. It becomes a lamp first, with all the light it gives.

    Args:
        plane: Linear Rec.709 light of shape `(height, width, 3)`, or 4 with the coverage last and the light multiplied by it, as Blender and EXR hold it.
        lamps: Most lamps to find.

    Returns:
        Ok(setup, its suns from the brightest, then its other lamps, the one that changes the picture most first), or an `ABSENT` fault for a picture that covers nothing.
    """
    wide = plane.shape[1] >= plane.shape[0]
    return (
        fitted(numpy.ascontiguousarray(plane, dtype=numpy.float32), (96, 32) if wide else (32, 96), filtername="box")
        .filter_with(lambda swatch: swatch.shape[2] < 4 or bool((swatch[..., 3] > 0.0).any()), lambda _: Fault.of(Reason.ABSENT, "photograph", member="covered pixels"))
        .map(lambda swatch: _setup(swatch.astype(numpy.float64), lamps))
    )


def _setup(swatch: NDArray[numpy.float64], lamps: int, /) -> ReferenceLighting:
    rows, columns = swatch.shape[:2]
    covered = numpy.maximum(swatch[..., 3], 0.0) if swatch.shape[2] > 3 else numpy.ones((rows, columns))
    shone = numpy.divide(numpy.maximum(swatch[..., :3], 0.0), covered[..., None], out=numpy.zeros((rows, columns, 3)), where=covered[..., None] > 0.0)
    light = numpy.nan_to_num(shone, nan=0.0, posinf=_BRIGHTEST)
    level = light @ _LUMINANCE
    cover = float(covered.sum())
    usual = float((level * covered).sum()) / cover
    trace = _TRACE * usual * cover
    for _ in range(_SETTLING):
        usual = float((numpy.minimum(level, _GLARE * usual) * covered).sum()) / cover
    held = numpy.minimum(1.0, _GLARE * usual / numpy.maximum(level, 2.0**-30))[..., None]
    glare, light, level = light * (1.0 - held), light * held, numpy.minimum(level, _GLARE * usual)
    weight = covered / numpy.square(level + max(usual, 2.0**-30))
    whole = float(weight.sum())
    xs, ys = (2.0 * numpy.arange(columns) + 1.0) / columns - 1.0, 1.0 - (2.0 * numpy.arange(rows) + 1.0) / rows
    down, across = (numpy.exp(-_SHARPNESS[:, None, None] * numpy.square(places[:, None] - places)) for places in (ys, xs))

    def colored(share: NDArray[numpy.float64]) -> tuple[Gel, float]:
        most = float(share.max())
        red, green, blue = map(float, share / most) if most > 0.0 else (1.0, 1.0, 1.0)
        return Gel(color=(red, green, blue)), most

    def suns(places: NDArray[numpy.float64], shone: NDArray[numpy.float64], count: int) -> tuple[Highlight, ...]:
        if not (count and shone.size):
            return ()
        levels = shone @ _LUMINANCE
        near = numpy.square(places - places[levels.argmax()]).sum(axis=1) < _REACH**2
        total = float(levels[near].sum())
        if total <= trace:
            return suns(places[~near], shone[~near], count)
        x, y = map(float, levels[near] @ places[near] / total)
        spread = float(levels[near] @ numpy.square(places[near] - (x, y)).sum(axis=1)) / total
        sharpness = 1.0 / max(spread, 1.0 / float(_SHARPNESS[-1]))
        glow = numpy.outer(numpy.exp(-sharpness * numpy.square(ys - y)), numpy.exp(-sharpness * numpy.square(xs - x)))
        gel, intensity = colored(shone[near].sum(axis=0) / float((glow * covered).sum()))
        return (Highlight(center=(x, y), sharpness=sharpness, intensity=intensity, gel=gel), *suns(places[~near], shone[~near], count - 1))

    def seen(rising: NDArray[numpy.float64], plane: NDArray[numpy.float64], crossing: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        return numpy.asarray(rising.transpose(0, 2, 1) @ plane @ crossing)

    power = numpy.maximum(seen(numpy.square(down), weight, numpy.square(across)) - numpy.square(seen(down, weight, across)) / whole, 1e-6 * whole)

    def solved(glows: tuple[_Glow, ...]) -> _Fit:
        shapes = numpy.stack((numpy.ones((rows, columns)), *(numpy.outer(down[scale, :, row], across[scale, :, column]) for scale, row, column in glows)))
        weighted = shapes * weight
        shared = numpy.einsum("aij,bij->ab", weighted, shapes)
        shares = numpy.stack([_shared(shared + 1e-9 * shared[0, 0] * numpy.eye(len(shapes)), held) for held in numpy.einsum("aij,ijc->ca", weighted, light)], axis=-1)
        left = light - numpy.einsum("aij,ac->ijc", shapes, shares)
        return _Fit(glows, shares, left, float((weight[..., None] * numpy.square(left)).sum()))

    def brightest(fit: _Fit) -> _Glow:
        gain = sum(numpy.square(numpy.maximum(seen(down, fit.left[..., lane] * weight, across), 0.0)) for lane in range(3)) / power
        scale, row, column = numpy.unravel_index(int(numpy.argmax(gain)), power.shape)
        return int(scale), int(row), int(column)

    def settled(fit: _Fit) -> _Fit:
        for _ in range(_SWEEPS):
            before = fit.glows
            for lamp in range(len(before)):
                rest = solved((*fit.glows[:lamp], *fit.glows[lamp + 1 :]))
                fit = solved((*fit.glows[:lamp], brightest(rest), *fit.glows[lamp + 1 :]))
            if fit.glows == before:
                break
        return fit

    outshining = numpy.nonzero((glare @ _LUMINANCE) * covered)
    found_suns = suns(numpy.stack((xs[outshining[1]], ys[outshining[0]]), axis=1), (glare * covered[..., None])[outshining], lamps)
    fit = solved(())
    least = _TRACE * fit.error
    for _ in range(lamps - len(found_suns)):
        found = settled(solved((*fit.glows, brightest(fit)))) if fit.error > 0.0 else fit
        if fit.error - found.error <= least:
            break
        fit = found

    def lamp(glow: _Glow, light: tuple[Gel, float]) -> Highlight:
        (scale, row, column), (gel, intensity) = glow, light
        return Highlight(center=(float(xs[column]), float(ys[row])), sharpness=float(_SHARPNESS[scale]), intensity=intensity, gel=gel)

    (tint, even), *lit = map(colored, fit.shares)
    return ReferenceLighting(tint=tint, level=even, highlights=(*found_suns, *(found for found in starmap(lamp, zip(fit.glows, lit, strict=True)) if found.intensity > 0.0)))


def _shared(shared: NDArray[numpy.float64], held: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
    """Solves the share of each shape, dropping the most negative until none is."""
    kept = numpy.arange(held.size)
    while (found := numpy.linalg.solve(shared[numpy.ix_(kept, kept)], held[kept])).min() < 0.0 and kept.size > 1:
        kept = numpy.delete(kept, found.argmin())
    shares = numpy.zeros_like(held)
    shares[kept] = numpy.maximum(found, 0.0)
    return shares


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["fitted_lighting"]
