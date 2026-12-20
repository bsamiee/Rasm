"""Scrambled Sobol integration with streaming Welford replicate error, pixel footprint integrals, and soft disc populations splatted with occlusion into rasters."""

from collections.abc import Callable, Iterable, Iterator, Sequence
from functools import partial, reduce
import math
import sys
from typing import Annotated

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
from optype import CanAdd
from scipy.stats import qmc

from rasm.rasters.geometry.arithmetic import Arithmetic, smoothstep
from rasm.rasters.geometry.frames import Raster, Region
from rasm.rasters.sampling.tiles import rng, Seed, uniforms
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Positive, Unit
from rasm.records.stores import content_hash

# --- [TYPES] ----------------------------------------------------------------------------

type _Moments = tuple[int, NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64]]

# --- [MODELS] ---------------------------------------------------------------------------


class Precision(msgspec.Struct, frozen=True, kw_only=True):
    """Scrambled Sobol resolution and independent error replicates."""

    power: Annotated[int, msgspec.Meta(ge=0, le=64)] = 6
    replicates: Annotated[int, msgspec.Meta(ge=2)] = 4
    seed: Seed = 0
    absolute: NonNegative = 1e-4
    relative: NonNegative = 1e-3

    def points(self, dimensions: int, replicate: int, *, key: tuple[int, ...] = ()) -> NDArray[numpy.float64]:
        """Returns complete scrambled Sobol net for one replicate and non-negative key."""
        return qmc.Sobol(dimensions, scramble=True, bits=64, rng=rng(content_hash(Precision), self.seed, replicate, *key)).random_base2(self.power)


class Estimate[T](msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Estimated value with replicate standard error of the mean accumulated via streaming Welford."""

    value: T
    standard_error: NDArray[numpy.float64]
    precision: Precision
    replicates: NDArray[numpy.float64] | None = None

    @staticmethod
    def streamed(observations: Iterable[NDArray[numpy.float64]], precision: Precision) -> "Estimate[NDArray[numpy.float64]]":
        """Update the mean and standard error across replicates using Welford's algorithm."""
        return _estimate(_moments(observations), precision)

    @staticmethod
    def of(replicates: NDArray[numpy.float64], precision: Precision) -> "Estimate[NDArray[numpy.float64]]":
        """Returns replicate mean and standard error of the mean over an existing replicate stack."""
        return msgspec.structs.replace(Estimate.streamed(replicates, precision), replicates=replicates)

    def holding[U](self, value: U) -> "Estimate[U]":
        """Returns same statistics over another value."""
        return Estimate(value=value, standard_error=self.standard_error, precision=self.precision, replicates=self.replicates)


class Disc(msgspec.Struct, frozen=True, kw_only=True):
    """Stable population member with global center and physical radius."""

    cell: tuple[int, ...]
    center: tuple[float, float]
    radius: float
    gain: float
    tone: float


class Population(msgspec.Struct, frozen=True, kw_only=True):
    """Soft discs in square cells with presence, size, fade, and edge, each cell drawing stable uniforms from a draw stream."""

    spacing: Annotated[Positive, msgspec.Meta(description="Cell width")] = 0.01
    density: Annotated[Unit, msgspec.Meta(description="Share of cells holding a disc")] = 0.5
    size: Annotated[float, msgspec.Meta(ge=sys.float_info.min, le=0.5, description="Disc diameter over cell width")] = 0.2
    variation: Annotated[Unit, msgspec.Meta(description="Diameter shrink share below size")] = 0.5
    spread: Annotated[NonNegative, msgspec.Meta(description="Per-disc gain drop in stops")] = 1.0
    softness: Annotated[Unit, msgspec.Meta(description="Edge fade over radius before pixel filtering")] = 0.5

    def covering(self, bounds: Region) -> NDArray[numpy.int64]:
        """Returns cells with discs able to intersect global bounds, rows bottom first."""
        radius = self.size / 2.0
        columns = numpy.arange(math.floor(bounds.left / self.spacing - radius) - 1, math.floor(bounds.right / self.spacing + radius) + 1, dtype=numpy.int64)
        rows = numpy.arange(math.floor(bounds.bottom / self.spacing - radius) - 1, math.floor(bounds.top / self.spacing + radius) + 1, dtype=numpy.int64)
        return numpy.stack(numpy.broadcast_arrays(columns, rows[:, None]), axis=-1).reshape(-1, 2)

    def occupied(self, cells: NDArray[numpy.int64], stream: int) -> tuple[NDArray[numpy.int64], NDArray[numpy.float64]]:
        """Returns the cells holding a disc with their six uniforms: presence, size, gain, tone, and two center offsets."""
        values = uniforms(cells, stream, 6)
        kept = values[:, 0] < self.density
        return cells[kept], values[kept]

    def placed[V: Arithmetic](self, cell: tuple[CanAdd[float, V], CanAdd[float, V]], draws: Sequence[V], exp2: Callable[[V], V], *, spacing: float, scale: V | float = 1.0) -> tuple[V, V, V, V]:
        """Returns the center abscissa and ordinate, radius, and peak gain of an occupied cell from its six uniforms at lattice `spacing` and depth `scale`."""
        return placement(cell, draws, exp2, spacing=spacing, diameter=self.spacing * self.size, variation=self.variation, spread=self.spread, scale=scale)

    def discs(self, bounds: Region, stream: int = 0) -> tuple[Disc, ...]:
        """Returns occupied members of cells covering global bounds, in cell order."""
        cells, values = self.occupied(self.covering(bounds), stream)
        centers, radii, gains = self._placements(cells, values)
        return tuple(
            Disc(cell=tuple(cell), center=(center[0], center[1]), radius=radius, gain=gain, tone=tone)
            for cell, center, radius, gain, tone in zip(cells.tolist(), centers.tolist(), radii.tolist(), gains.tolist(), values[:, 3].tolist())
        )

    def integrated(self, raster: Raster, *, precision: Precision, stream: int = 0, paint: Callable[[float], float] = float) -> Outcome[Estimate[NDArray[numpy.float64]]]:
        """Estimates disc coverage and covered paint per pixel using streaming Welford accumulation.

        Returns:
            `(rows, columns, 2)` coverage and covered paint, or `FAILED` fault.
        """
        return self.sampled(raster, partial(Estimate.streamed, precision=precision), precision=precision, stream=stream, paint=paint)

    def sampled[T](self, raster: Raster, collect: Callable[[Iterable[NDArray[numpy.float64]]], T], *, precision: Precision, stream: int = 0, paint: Callable[[float], float] = float) -> Outcome[T]:
        """Reduces rasterized disc coverage and painted tone one independent replicate at a time."""

        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def computed() -> T:
            cells, values = self.occupied(self.covering(raster.bounds), stream)
            centers, radii, gains = self._placements(cells, values)
            paints = numpy.fromiter(map(paint, values[:, 3].tolist()), dtype=numpy.float64, count=len(values))
            step, (height, width) = raster.step, raster.shape
            origin = (raster.bounds.left, raster.bounds.bottom)
            pixel_area = numpy.prod(step)
            area = math.pi * radii**2 * gains

            def replicated(replicate: int) -> NDArray[numpy.float64]:
                rotation = uniforms(numpy.column_stack((cells, numpy.full((len(cells), 2), (precision.seed, replicate)))), stream, 2)
                net = (precision.points(2, replicate) + rotation[:, None]) % 1.0
                radial, angle = numpy.sqrt(net[..., 0]), math.tau * net[..., 1]
                offsets = (radii[:, None] * radial)[..., None] * numpy.stack((numpy.cos(angle), numpy.sin(angle)), axis=-1)
                columns, bottom_rows = numpy.moveaxis(numpy.floor((centers[:, None] + offsets - origin) / step).astype(numpy.intp), -1, 0)
                inside = numpy.nonzero((columns >= 0) & (columns < width) & (bottom_rows >= 0) & (bottom_rows < height))
                bins = (height - 1 - bottom_rows[inside]) * width + columns[inside]
                mass = area[inside[0]] / (pixel_area * net.shape[1])
                if self.softness:
                    mass = mass * smoothstep(numpy.minimum((1.0 - radial[inside]) / self.softness, 1.0))
                channels = (numpy.bincount(bins, weights=weights, minlength=height * width) for weights in (mass, mass * paints[inside[0]]))
                return numpy.stack(tuple(channels), axis=-1, dtype=numpy.float64).reshape(height, width, 2)

            return collect(map(replicated, range(precision.replicates)))

        return computed().map_error(partial(Fault.of, Reason.FAILED, self))

    def _placements(self, cells: NDArray[numpy.int64], values: NDArray[numpy.float64]) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Returns `(discs, 2)` centers, radii, and peak gains of occupied cells and their uniforms at the population's own spacing."""
        column, row = cells[:, :2].T
        across, up, radii, gains = self.placed((column, row), tuple(values.T), numpy.exp2, spacing=self.spacing)
        return numpy.column_stack((across, up)), radii, gains


# --- [OPERATIONS] -----------------------------------------------------------------------


def _moments(observations: Iterable[NDArray[numpy.float64]]) -> _Moments | None:
    """Accumulates Welford moments in coordinates centered on the first observation."""
    samples = iter(observations)
    first = next(samples, None)
    if first is None:
        return None
    origin = numpy.array(first, dtype=numpy.float64, copy=True)

    def updated(state: _Moments, sample: NDArray[numpy.float64]) -> _Moments:
        count, anchor, mean, squared = state
        delta = numpy.asarray(sample, dtype=numpy.float64) - anchor - mean
        change = delta / (count + 1)
        return count + 1, anchor, mean + change, squared + (delta * (count / (count + 1))) * delta

    zero = numpy.zeros_like(origin)
    return reduce(updated, samples, (1, origin, zero, zero))


def _estimate(state: _Moments | None, precision: Precision) -> Estimate[NDArray[numpy.float64]]:
    """Returns replicate standard error from a sample variance."""
    if state is None:
        raise ValueError("Expected at least two observations, received 0")
    count, origin, mean, squared = state
    if count < 2:
        raise ValueError(f"Expected at least two observations, received {count}")
    return Estimate(value=numpy.asarray(origin + mean), standard_error=numpy.asarray(numpy.sqrt(squared / ((count - 1) * count))), precision=precision)


def stream_outcomes(observations: Iterable[Outcome[NDArray[numpy.float64]]], precision: Precision) -> Outcome[Estimate[NDArray[numpy.float64]]]:
    """Streams fallible replicate observations through Welford online mean/variance, retaining all faults in order without stacking replicates."""
    faults: list[Fault] = []

    def samples() -> Iterator[NDArray[numpy.float64]]:
        for result in observations:
            match result:
                case Error(other):
                    faults.extend(other)
                case Ok(sample):
                    if not faults:
                        yield sample

    moments = _moments(samples())
    match faults:
        case [first, *rest]:
            return Error((first, *rest))
        case _:
            return catch(_estimate, exception=ValueError)(moments, precision).map_error(partial(Fault.of, Reason.FAILED, precision))


def placement[V: Arithmetic](
    cell: tuple[CanAdd[float, V], CanAdd[float, V]],
    draws: Sequence[V],
    exp2: Callable[[V], V],
    *,
    spacing: V | float,
    diameter: V | float,
    variation: V | float,
    spread: V | float,
    scale: V | float = 1.0,
) -> tuple[V, V, V, V]:
    """Returns the center abscissa and ordinate, radius, and peak gain of an occupied cell from its six uniforms.

    Args:
        cell: Lattice column and row.
        draws: Six uniforms of the cell: presence, size, gain, tone, and two center offsets.
        exp2: Exponentiation over the operands.
        spacing: Lattice spacing.
        diameter: Largest disc diameter at unit scale.
        variation: Diameter shrink share below the largest.
        spread: Gain drop in stops at the largest draw.
        scale: Depth scale of the radius.

    Returns:
        Center abscissa, center ordinate, radius, and peak gain.
    """
    column, row = cell
    _, size, gain, _, across, up = draws
    return (column + 0.25 + across * 0.5) * spacing, (row + 0.25 + up * 0.5) * spacing, (1.0 - size * variation) * scale * (diameter * 0.5), exp2(gain * spread * -1.0)


def integrated(
    request: msgspec.Struct, field: Callable[[NDArray[numpy.float64]], Outcome[NDArray[numpy.float64]]], bounds: tuple[tuple[float, ...], tuple[float, ...]], *, precision: Precision
) -> Outcome[Estimate[NDArray[numpy.float64]]]:
    """Estimates a positive rectangular field integral with streaming Welford replicate standard error."""
    lower, upper = numpy.asarray(bounds, dtype=numpy.float64)
    width = upper - lower
    volume = numpy.prod(width)

    @catch(exception=FloatingPointError)
    @numpy.errstate(over="raise", divide="raise", invalid="raise")
    def averaged(values: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        return numpy.asarray(numpy.mean(values, axis=0) * volume)

    return stream_outcomes(
        (
            field(lower + width * precision.points(len(lower), replicate)).bind(lambda values: averaged(values).map_error(partial(Fault.of, Reason.FAILED, request)))
            for replicate in range(precision.replicates)
        ),
        precision,
    )


def footprint(field: Callable[[NDArray[numpy.float64]], Outcome[NDArray[numpy.float64]]], raster: Raster, precision: Precision) -> Outcome[Estimate[NDArray[numpy.float64]]]:
    """Estimates the mean of `field`, read at `(points, 2)` global positions as `(points, channels)`, over each pixel's square footprint via streaming Welford.

    Returns:
        `(rows, columns, channels)` footprint means with replicate error, or the field's faults.
    """
    return stream_outcomes(footprints(field, raster, precision), precision)


def footprints(field: Callable[[NDArray[numpy.float64]], Outcome[NDArray[numpy.float64]]], raster: Raster, precision: Precision) -> Iterator[Outcome[NDArray[numpy.float64]]]:
    """Yields each independently sampled pixel footprint for joint propagation through nonlinear operations."""
    x, y = raster.axes(0.0, 1.0)
    step = raster.step

    def replicated(offsets: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
        across, up = x[:, None] + offsets[:, 0], offsets[:, 1]
        return accumulated(
            field(numpy.stack(numpy.broadcast_arrays(across, row + up), axis=-1).reshape(-1, 2)).map(lambda values: values.reshape(len(x), len(offsets), -1).mean(axis=1)) for row in y
        ).map(partial(numpy.stack, dtype=numpy.float64))

    return (replicated(precision.points(2, replicate) * step) for replicate in range(precision.replicates))


def transmitted(gains: NDArray[numpy.float64], coverage: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Returns light passing every nearer disc, the product over `(discs, points)` coverage of one less each disc's gain-weighted coverage."""
    return numpy.asarray(numpy.prod(1.0 - gains[:, None] * coverage, axis=0), dtype=numpy.float64)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Disc", "Estimate", "Population", "Precision", "footprint", "footprints", "integrated", "placement", "transmitted"]
