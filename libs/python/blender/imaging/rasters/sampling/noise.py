"""Deterministic random streams, particles, tileable noise, and stripes that come and go over a cell pattern."""

from collections.abc import Callable
import functools
import math
from types import MemberDescriptorType
from typing import Annotated, Final

import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
from scipy import fft, ndimage
from scipy.special import ndtri
from scipy.stats import rankdata

from rasm.rasters.arithmetic import ARRAYS, gaussian
from rasm.rasters.files.buffers import by_rows, Depth, native_blue_noise, pixels
from rasm.rasters.frames import Raster
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Positive
from rasm.records.hashes import content_hash, ContentHash

# --- [VALUES] ---------------------------------------------------------------------------

SEED_BOUND: Final = 2 ** (numpy.finfo(numpy.float32).nmant + 1)
SPLITMIX_GAMMA: Final = numpy.uint64(0x9E3779B97F4A7C15)
SPLITMIX_MUL1: Final = numpy.uint64(0xBF58476D1CE4E5B9)
SPLITMIX_MUL2: Final = numpy.uint64(0x94D049BB133111EB)
UINT53_SCALE: Final = 1.0 / float(1 << 53)

# --- [TYPES] ----------------------------------------------------------------------------

type Seed = Annotated[int, msgspec.Meta(ge=0, le=SEED_BOUND, description="Number selecting the pattern")]


class Specks(msgspec.Struct, frozen=True, kw_only=True):
    """Front-element dirt with a 1/f spectrum, one pattern in frame shares per seed. A larger picture adds only finer detail to it."""

    coverage: Annotated[float, msgspec.Meta(ge=0.01, le=1.0)] = 0.2
    scale: Annotated[float, msgspec.Meta(ge=0.001, le=0.5)] = 0.05
    seed: Seed = 0

    def field(self, size: tuple[int, int]) -> NDArray[numpy.float32]:
        """Returns float32 dirt coverage, zero on clean lens, at positive frame extent (height, width)."""
        height, width = size
        waves = numpy.arange((width - 1) // 2 + 1)
        steepest = (height - 1) // 2
        spectrum = numpy.zeros((height, width // 2 + 1), dtype=numpy.complex64)

        def draw(rows: "slice[int, int, None]") -> None:
            """Draws each wave by its count of cycles over the frame, its phase at the first pixel's center."""
            down = numpy.arange(rows.start, rows.stop)[:, None] - steepest
            keys = numpy.stack(numpy.broadcast_arrays(down, waves), axis=-1).reshape(-1, 2)
            real, imaginary = gaussian(*uniforms(keys, stream(Specks), 2, seed=self.seed).T, ARRAYS)
            fall, across = down / height, waves / width
            gain = numpy.exp(1j * math.pi * (fall + across)) / numpy.hypot(numpy.hypot(fall, across) * max(size), 1.0 / self.scale)
            spectrum[down[:, 0], : waves.size] = (real + 1j * imaginary).reshape(gain.shape) * gain

        by_rows(draw, 2 * steepest + 1, 8 * waves.size)
        spectrum[0, 0] = 0.0
        smudge = fft.irfft2(spectrum, s=size, norm="forward", workers=-1)
        floor, peak = numpy.quantile(smudge, (1.0 - self.coverage, 1.0 - self.coverage / 1000.0))
        return numpy.asarray(numpy.clip((smudge - floor) / (peak - floor), 0.0, 1.0) if peak > floor else numpy.zeros(size), dtype=numpy.float32)


class Stripes(msgspec.Struct, frozen=True, kw_only=True):
    """One stripe per square cell, shown where its site is the nearest to a line across the cells, for scratches, bars and rain.

    Moving the line through the cells grows, narrows and replaces stripes that keep their place across.
    """

    spacing: Positive
    width: NonNegative

    def coverage(self, raster: Raster, height: float, /, *, stream: int = 0, paint: Callable[[float], float] = float) -> NDArray[numpy.float64]:
        """Returns the share of each pixel column under a stripe, and that share weighted by `paint` of the stripe's uniform tone.

        `height` places the line in cells.

        Returns:
            `(columns, 2)` coverage and covered paint.
        """
        columns = raster.shape[1]
        edges = (raster.bounds.left + (raster.bounds.right - raster.bounds.left) * numpy.arange(columns + 1) / columns) / self.spacing
        first, last, row = (int(numpy.floor(place)) for place in (edges[0], edges[-1], height))
        strips, near = numpy.arange(first, last + 1, dtype=numpy.int64), numpy.arange(-1, 2, dtype=numpy.int64)
        cells = numpy.stack(numpy.meshgrid(numpy.arange(first - 1, last + 2), row + near, indexing="ij"), axis=-1, dtype=numpy.int64)
        draws = uniforms(cells.reshape(-1, 2), stream, 2).reshape(cells.shape)[numpy.arange(strips.size)[:, None] + near + 1].reshape(strips.size, -1, 2)

        x, y = numpy.moveaxis(draws + numpy.stack(numpy.meshgrid(near, near, indexing="ij"), axis=-1).reshape(-1, 2) - (0.0, height - row), -1, 0)
        reach, distance = self.width / self.spacing / 2.0, x**2 + y**2
        slope, offset = 2.0 * (x[:, None, :] - x[..., None]), distance[:, None, :] - distance[..., None]
        bisector = numpy.divide(offset, slope, out=numpy.full_like(offset, numpy.inf), where=slope != 0.0)
        lower = numpy.maximum(numpy.maximum(0.0, x - reach), numpy.where(slope < 0.0, bisector, -numpy.inf).max(axis=2))
        upper = numpy.minimum(numpy.minimum(1.0, x + reach), numpy.where(slope > 0.0, bisector, numpy.inf).min(axis=2))
        earlier = numpy.tri(x.shape[1], k=-1, dtype=numpy.bool)
        shown = (upper > lower) & ~((slope == 0.0) & ((offset < 0.0) | ((offset == 0.0) & earlier))).any(axis=2)

        knots = numpy.concatenate([(side + strips[:, None])[shown] for side in (lower, upper)])
        weights = numpy.array([(1.0, paint(tone)) for tone in draws[..., 1][shown].tolist()], dtype=numpy.float64).reshape(-1, 2)
        order = knots.argsort()
        places = numpy.concatenate(([edges[0]], knots[order].clip(edges[0], edges[-1]), [edges[-1]]))
        density = numpy.cumulative_sum(numpy.concatenate((weights, -weights))[order], axis=0, include_initial=True)
        total = numpy.cumulative_sum(density * numpy.diff(places)[:, None], axis=0, include_initial=True)
        integral = numpy.column_stack([numpy.interp(edges, places, column) for column in total.T])
        return numpy.asarray(numpy.diff(integral, axis=0) / numpy.diff(edges)[:, None], dtype=numpy.float64)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DRAWS]


def rng(content: ContentHash, *key: int) -> numpy.random.Generator:
    """Seeds independent generator from content hash and key."""
    return numpy.random.default_rng(numpy.random.SeedSequence(int.from_bytes(content, "little"), spawn_key=key))


def stream(*parts: object) -> int:
    """Returns the draw stream of a key path within the float32 significand, record fields keyed by struct and name, kinds by qualified name, and integers by text."""

    def spelled(part: object) -> str:
        match part:
            case MemberDescriptorType(__objclass__=kind, __name__=name):
                return f"{kind.__qualname__}.{name}"
            case type():
                return part.__qualname__
            case _:
                return str(part)

    return int.from_bytes(content_hash(numpy.random.SeedSequence, msgspec.msgpack.encode(tuple(map(spelled, parts))))[: (numpy.finfo(numpy.float32).nmant + 1) // 8], "little")


def uniforms(keys: NDArray[numpy.int64], stream: int, count: int, *, seed: int = 0) -> NDArray[numpy.float64]:
    """Returns `count` deterministic, tile-order-invariant `[0, 1)` uniforms per integer key row via vectorized uint64 counter hashing."""
    row_count = len(keys)
    if row_count == 0 or count == 0:
        return numpy.empty((row_count, count), dtype=numpy.float64)
    columns = math.prod(keys.shape[1:])
    rows = numpy.ascontiguousarray(keys, dtype=numpy.int64).reshape(row_count, columns).view(numpy.uint64)
    with numpy.errstate(over="ignore"):
        base = numpy.full(row_count, numpy.uint64(stream & 0xFFFFFFFFFFFFFFFF), dtype=numpy.uint64)
        base = splitmix64(base + SPLITMIX_GAMMA)
        base = splitmix64((base ^ numpy.uint64(seed & 0xFFFFFFFFFFFFFFFF)) + SPLITMIX_GAMMA)
        base = functools.reduce(lambda acc, col: splitmix64((acc ^ rows[:, col]) + SPLITMIX_GAMMA), range(columns), base)
        counters = (numpy.arange(count, dtype=numpy.uint64) + numpy.uint64(1)) * SPLITMIX_GAMMA
        hashed = splitmix64(base[:, None] + counters[None, :])
    return numpy.asarray((hashed >> numpy.uint64(11)).astype(numpy.float64) * UINT53_SCALE, dtype=numpy.float64)


def splitmix64(state: NDArray[numpy.uint64]) -> NDArray[numpy.uint64]:
    """Applies one bijective SplitMix64 avalanche round in vectorized uint64 arithmetic."""
    with numpy.errstate(over="ignore"):
        mixed = (state ^ (state >> numpy.uint64(30))) * SPLITMIX_MUL1
        mixed = (mixed ^ (mixed >> numpy.uint64(27))) * SPLITMIX_MUL2
        return numpy.asarray(mixed ^ (mixed >> numpy.uint64(31)), dtype=numpy.uint64)


# --- [TILES]


def blue_noise_tile(channels: int = 4) -> NDArray[numpy.float32]:
    """Returns a read-only `(256, 256, channels)` float32 uniform blue-noise tile backed by OpenImageIO."""
    base = native_blue_noise()
    if channels == base.shape[2]:
        return base
    sliced = numpy.ascontiguousarray(base[..., :channels], dtype=numpy.float32)
    sliced.setflags(write=False)
    return sliced


def gaussian_tile(generator: numpy.random.Generator, side: int, channels: int, deviation: float = 1.0) -> NDArray[numpy.float32]:
    """Returns a seamless `(side, side, channels)` tile of standardized normal draws low-pass filtered by a Gaussian of `deviation` pixels."""
    draw = generator.standard_normal((channels, side, side), dtype=numpy.float32)
    return standardized(numpy.moveaxis(numpy.fft.irfft2(ndimage.fourier_gaussian(numpy.fft.rfft2(draw), sigma=(0.0, deviation, deviation), n=side), s=(side, side)), 0, -1))


def ranks(image: OpenImageIO.ImageBuf) -> Outcome[NDArray[numpy.float32]]:
    """Returns the first channel of a provider rank image (`ImageBufAlgo.bluenoise_image`) as centered unit ranks with rows bottom first."""
    return pixels(image, Depth.UINT16).map(lambda codes: (codes[::-1, :, :1].astype(numpy.float32) + 0.5) / float(codes[..., :1].size))


# --- [STATISTICS]


def standardized(plane: NDArray[numpy.float32 | numpy.float64]) -> NDArray[numpy.float32]:
    """Shifts and scales each channel to zero mean and unit second moment, with constant channels mapped to zero."""
    offsets = numpy.subtract(plane, plane[:1, :1], dtype=numpy.float64)
    centered = numpy.subtract(offsets, offsets.mean(axis=(0, 1)), out=offsets)
    deviation = numpy.sqrt(numpy.einsum("ij...,ij...->...", centered, centered) / math.prod(plane.shape[:2]))
    normalized = numpy.zeros(plane.shape, dtype=numpy.float32)
    numpy.divide(centered, deviation, out=normalized, where=deviation != 0.0)
    return normalized


def normal_scores(plane: NDArray[numpy.float32 | numpy.float64]) -> NDArray[numpy.float32]:
    """Maps each channel to standardized normal scores, averaging tied ranks."""
    values = plane.reshape(-1, plane.shape[-1])
    return standardized(ndtri((rankdata(values, axis=0) - 0.5) / values.shape[0]).reshape(plane.shape))


def correlated(plane: NDArray[numpy.float32]) -> NDArray[numpy.float64]:
    """Returns per-channel mean products of width, height, diagonal, and antidiagonal neighbor pairs on a wrapped tile, one row per pair."""
    right, down = numpy.roll(plane, -1, axis=1), numpy.roll(plane, -1, axis=0)
    pairs = ((plane, right), (plane, down), (plane, numpy.roll(right, -1, axis=0)), (right, down))
    return numpy.stack([numpy.einsum("ijc,ijc->c", a, b, dtype=numpy.float64) for a, b in pairs], dtype=numpy.float64) / math.prod(plane.shape[:2])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SEED_BOUND", "Seed", "Specks", "Stripes", "blue_noise_tile", "correlated", "gaussian_tile", "normal_scores", "ranks", "rng", "stream", "uniforms"]
