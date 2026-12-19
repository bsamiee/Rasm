"""Scrambled Sobol integration with streaming Welford replicate error, pixel footprint integrals, and soft disc populations splatted with occlusion into rasters."""

from collections.abc import Callable, Iterable, Sequence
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

from rasm.records import accumulated, content_hash, Fault, NonNegative, Outcome, Positive, Reason, Unit

from ..geometry.arithmetic import Arithmetic, smoothstep
from ..geometry.frames import Raster, Region
from .tiles import rng, Seed, uniforms

# --- [TYPES] ----------------------------------------------------------------------------

type WelfordState = tuple[int, NDArray[numpy.float64] | None, NDArray[numpy.float64] | None]
type StreamState = tuple[WelfordState, tuple[Fault, ...]]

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
        """Accumulates replicate mean and standard error of the mean in O(1) working memory via Welford's online algorithm."""
        count, mean, m2 = reduce(welford_step, observations, (0, None, None))
        if mean is None or m2 is None or count < 2:
            message = f"Estimate.streamed requires at least 2 observations, received {count}"
            raise ValueError(message)
        sem = numpy.sqrt(numpy.maximum(m2 / ((count - 1) * count), 0.0))
        return Estimate(value=mean, standard_error=numpy.asarray(sem, dtype=numpy.float64), precision=precision)

    @staticmethod
    def of(replicates: NDArray[numpy.float64], precision: Precision) -> "Estimate[NDArray[numpy.float64]]":
        """Returns replicate mean and standard error of the mean over an existing replicate stack."""
        streamed = Estimate.streamed(replicates, precision)
        return Estimate(value=streamed.value, standard_error=streamed.standard_error, precision=precision, replicates=replicates)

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
        return numpy.stack(numpy.meshgrid(columns, rows), axis=-1).reshape(-1, 2)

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
        """Estimates mean disc coverage and covered `paint` tone over each pixel of `raster` using streaming Welford accumulation.

        Returns:
            `(rows, columns, 2)` coverage and covered paint, or `FAILED` fault.
        """

        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def computed() -> Estimate[NDArray[numpy.float64]]:
            cells, values = self.occupied(self.covering(raster.bounds), stream)
            centers, radii, gains = self._placements(cells, values)
            paints = numpy.column_stack((numpy.ones(len(values)), numpy.array([paint(tone) for tone in values[:, 3].tolist()], dtype=numpy.float64).reshape(-1)))
            step, (height, width) = raster.step, raster.shape
            area = float(numpy.prod(step))

            def replicated(replicate: int) -> NDArray[numpy.float64]:
                rotation = uniforms(numpy.column_stack((cells, numpy.full((len(cells), 2), (precision.seed, replicate)))), stream, 2)
                net = (precision.points(2, replicate) + rotation[:, None]) % 1.0
                radial, angle = numpy.sqrt(net[..., 0]), math.tau * net[..., 1]
                points = (centers[:, None] + radii[:, None, None] * radial[..., None] * numpy.stack((numpy.cos(angle), numpy.sin(angle)), axis=-1)).reshape(-1, 2)
                profile = numpy.ones_like(radial) if self.softness == 0.0 else smoothstep(numpy.minimum((1.0 - radial) / self.softness, 1.0))
                masses = ((profile * (math.pi * radii**2 * gains / (area * net.shape[1]))[:, None])[..., None] * paints[:, None]).reshape(-1, 2)
                columns = numpy.floor((points[:, 0] - raster.bounds.left) / step[0]).astype(numpy.intp)
                rows = height - 1 - numpy.floor((points[:, 1] - raster.bounds.bottom) / step[1]).astype(numpy.intp)
                inside = (columns >= 0) & (columns < width) & (rows >= 0) & (rows < height)
                sums = numpy.zeros((height * width, 2), dtype=numpy.float64)
                numpy.add.at(sums, (rows * width + columns)[inside], masses[inside])
                return sums.reshape(height, width, 2)

            return Estimate.streamed((replicated(replicate) for replicate in range(precision.replicates)), precision)

        return computed().map_error(partial(Fault.of, Reason.FAILED, self))

    def _placements(self, cells: NDArray[numpy.int64], values: NDArray[numpy.float64]) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Returns `(discs, 2)` centers, radii, and peak gains of occupied cells and their uniforms at the population's own spacing."""
        column, row = cells[:, :2].T
        across, up, radii, gains = self.placed((column, row), tuple(values.T), numpy.exp2, spacing=self.spacing)
        return numpy.column_stack((across, up)), radii, gains


# --- [OPERATIONS] -----------------------------------------------------------------------


def welford_step(state: WelfordState, observation: NDArray[numpy.float64]) -> WelfordState:
    """Advances one streaming Welford mean and M2 observation in place over two float64 buffers."""
    count, mean, m2 = state
    sample = numpy.asarray(observation, dtype=numpy.float64)
    next_count = count + 1
    if mean is None or m2 is None:
        return (next_count, sample.copy(), numpy.zeros_like(sample, dtype=numpy.float64))
    delta = sample - mean
    mean += delta / next_count
    m2 += delta * (sample - mean)
    return (next_count, mean, m2)


def stream_outcomes(observations: Iterable[Outcome[NDArray[numpy.float64]]], precision: Precision) -> Outcome[Estimate[NDArray[numpy.float64]]]:
    """Streams fallible replicate observations through Welford online mean/variance, retaining all faults in order without stacking replicates."""

    def fold(state: StreamState, result: Outcome[NDArray[numpy.float64]]) -> StreamState:
        welford, faults = state
        match result:
            case Error(errs):
                return (welford, (*faults, *errs))
            case Ok(sample):
                return (welford, faults) if faults else (welford_step(welford, sample), faults)

    (count, mean, m2), faults = reduce(fold, observations, ((0, None, None), ()))
    match faults:
        case (head, *rest):
            return Error((head, *rest))
        case _:
            if mean is None or m2 is None or count < 2:
                return Error(Fault.of(Reason.FAILED, precision, f"requires at least 2 replicates, got {count}"))
            sem = numpy.sqrt(numpy.maximum(m2 / ((count - 1) * count), 0.0))
            return Ok(Estimate(value=mean, standard_error=numpy.asarray(sem, dtype=numpy.float64), precision=precision))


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
    corners, step = raster.corners, raster.step
    _, columns = raster.shape

    def replicated(net: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
        return accumulated(field((row[:, None] + net * step).reshape(-1, 2)).map(lambda values: values.reshape(columns, len(net), -1).mean(axis=1)) for row in corners).map(
            lambda rows: numpy.stack(rows, dtype=numpy.float64)
        )

    return stream_outcomes((replicated(precision.points(2, replicate)) for replicate in range(precision.replicates)), precision)


def transmitted(gains: NDArray[numpy.float64], coverage: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Returns light passing every nearer disc, the product over `(discs, points)` coverage of one less each disc's gain-weighted coverage."""
    return numpy.asarray(numpy.prod(1.0 - gains[:, None] * coverage, axis=0), dtype=numpy.float64)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Disc", "Estimate", "Population", "Precision", "footprint", "integrated", "placement", "transmitted"]
