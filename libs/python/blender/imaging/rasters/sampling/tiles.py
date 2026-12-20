"""Seeded draws, vectorized counter-hash uniforms, seamless noise tiles, OIIO blue-noise tiles, and 31-band spectral lens kernels."""

from fractions import Fraction
import functools
import math
from types import MemberDescriptorType
from typing import Annotated, Final

from expression import NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
from scipy import ndimage
from scipy.fft import next_fast_len
from scipy.linalg.blas import dger
from scipy.signal import ZoomFFT
from scipy.special import ndtri
from scipy.stats import rankdata

from rasm.rasters.color.colorimetry import spectral_samples
from rasm.rasters.color.processors import matching, WorkingSpace
from rasm.rasters.files.buffers import Depth, native_blue_noise, pixels
from rasm.rasters.geometry.frames import Raster
from rasm.rasters.geometry.lenses import Aperture
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative
from rasm.records.stores import content_hash, ContentHash

# --- [TYPES] ----------------------------------------------------------------------------

type Seed = Annotated[int, msgspec.Meta(ge=0, le=SEED_BOUND)]

# --- [CONSTANTS] ------------------------------------------------------------------------

SEED_BOUND: Final = 2 ** (numpy.finfo(numpy.float32).nmant + 1)
SPECTRAL_BANDS: Final = 31
SPLITMIX_GAMMA: Final = numpy.uint64(0x9E3779B97F4A7C15)
SPLITMIX_MUL1: Final = numpy.uint64(0xBF58476D1CE4E5B9)
SPLITMIX_MUL2: Final = numpy.uint64(0x94D049BB133111EB)
UINT53_SCALE: Final = 1.0 / float(1 << 53)

# --- [MODELS] ---------------------------------------------------------------------------


class Pupil(msgspec.Struct, frozen=True, kw_only=True):
    """Bladed iris with 31-band CIE-weighted spectral diffraction accumulating in-place into one buffer."""

    iris: Aperture = Aperture(blades=6, rotation=math.pi / 6.0, roundness=0.0)
    squeeze: Annotated[float, msgspec.Meta(ge=1.0, le=2.0)] = 1.0
    core: NonNegative = 0.002

    def kernel(
        self, config: PyOpenColorIO.Config, data: Raster, *, camera: Raster, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR, bands: int = SPECTRAL_BANDS
    ) -> Outcome[Option[NDArray[numpy.float32]]]:
        """Returns spectral diffraction over `data` displacements in greater-camera-side shares, accumulated in-place over `bands` CIE-weighted wavelengths.

        Returns:
            RGB weights of shape `(2 * height - 1, 2 * width - 1, 3)` with unit channel sums, absent at zero core or a closed iris, or `FAILED` and `INVALID` faults.
        """
        if self.core == 0.0 or self.iris.obstruction == 1.0:
            return Ok(NOTHING)
        height, width = data.shape
        shape = (2 * height - 1, 2 * width - 1, 3)
        rows = spectral_samples(bands)
        side = 2 * next_fast_len(max(camera.shape))
        cam_bounds = camera.bounds
        sampling = Fraction(1.22 * 550.0) / (Fraction(self.core) * max(Fraction(cam_bounds.right) - Fraction(cam_bounds.left), Fraction(cam_bounds.top) - Fraction(cam_bounds.bottom)) * side)
        data_bounds = data.bounds
        horizontal_sampling = sampling * (Fraction(data_bounds.right) - Fraction(data_bounds.left)) / width
        vertical_sampling = sampling * (Fraction(data_bounds.top) - Fraction(data_bounds.bottom)) / height
        edges = numpy.linspace(-1.0, 1.0, side + 1)
        pupil = self.iris.coverage(self.squeeze * edges, -edges)

        horizontal_offsets, vertical_offsets = (numpy.arange(1 - extent, extent, dtype=numpy.float64) for extent in (width, height))

        def axis(offsets: NDArray[numpy.float64], frequency: Fraction) -> tuple[ZoomFFT, NDArray[numpy.float64]]:
            step = float(frequency - round(frequency))
            count = len(offsets)
            first = float((-(count // 2) * frequency) % 1)
            transform = ZoomFFT(side, (first, first + count * step), m=count, fs=1.0)
            if frequency <= 1:
                return transform, numpy.asarray(numpy.sinc(offsets * float(frequency)), dtype=numpy.float64)
            cycles = offsets * step
            phase = cycles - numpy.rint(cycles)
            return transform, numpy.divide(numpy.sinc(phase) * phase * float(1 / frequency), offsets, out=numpy.ones_like(offsets), where=offsets != 0.0)

        def spread(wavelength: float) -> NDArray[numpy.float64]:
            ratio = Fraction(wavelength).limit_denominator(2 * bands)
            horizontal, xfootprint = axis(horizontal_offsets, horizontal_sampling / ratio)
            vertical, yfootprint = axis(vertical_offsets, vertical_sampling / ratio)
            power = abs(vertical(horizontal(pupil, axis=1), axis=0) * yfootprint[:, None] * xfootprint[None, :]) ** 2
            return numpy.asarray(power.ravel() / power.sum(), dtype=numpy.float64)

        def accumulated_kernel(weights: NDArray[numpy.float64]) -> Option[NDArray[numpy.float32]]:
            total = numpy.zeros((math.prod(shape[:2]), shape[2]), dtype=numpy.float64, order="F")
            for wavelength, weight in zip(rows[:, 0].tolist(), weights, strict=True):
                total = dger(1.0, spread(wavelength), weight, a=total, overwrite_a=True)
            return Some(total.reshape(shape).astype(numpy.float32, order="C"))

        return matching(config, working, rows[:, 1:]).map(accumulated_kernel)


class Specks(msgspec.Struct, frozen=True, kw_only=True):
    """Seeded front-element dirt coverage with a 1/f spectrum."""

    coverage: Annotated[float, msgspec.Meta(ge=0.01, le=1.0)] = 0.2
    scale: Annotated[float, msgspec.Meta(ge=0.001, le=0.5)] = 0.05
    seed: Seed = 0

    def field(self, size: tuple[int, int]) -> NDArray[numpy.float32]:
        """Returns float32 dirt coverage, zero on clean lens, at positive frame extent (height, width)."""
        height, width = (max(2, extent) for extent in size)
        frequency = numpy.hypot(numpy.fft.fftfreq(height)[:, None], numpy.fft.rfftfreq(width)[None, :])
        noise = rng(content_hash(Specks), self.seed).standard_normal((height, width), dtype=numpy.float32)
        smudge = numpy.fft.irfft2(numpy.fft.rfft2(noise) / numpy.hypot(frequency, 1.0 / (self.scale * max(size))), s=(height, width), axes=(-2, -1))
        floor = numpy.quantile(smudge, 1.0 - self.coverage)
        return numpy.asarray(numpy.clip((smudge - floor) / (smudge.max() - floor), 0.0, 1.0)[: size[0], : size[1]], dtype=numpy.float32)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DRAWS]


def splitmix64(state: NDArray[numpy.uint64]) -> NDArray[numpy.uint64]:
    """Applies one bijective SplitMix64 avalanche round in vectorized uint64 arithmetic."""
    with numpy.errstate(over="ignore"):
        mixed = (state ^ (state >> numpy.uint64(30))) * SPLITMIX_MUL1
        mixed = (mixed ^ (mixed >> numpy.uint64(27))) * SPLITMIX_MUL2
        return numpy.asarray(mixed ^ (mixed >> numpy.uint64(31)), dtype=numpy.uint64)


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
    return numpy.stack([numpy.einsum("ijc,ijc->c", a, b, dtype=numpy.float64) for a, b in pairs]) / math.prod(plane.shape[:2])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SEED_BOUND", "SPECTRAL_BANDS", "Pupil", "Seed", "Specks", "blue_noise_tile", "correlated", "gaussian_tile", "normal_scores", "ranks", "rng", "stream", "uniforms"]
