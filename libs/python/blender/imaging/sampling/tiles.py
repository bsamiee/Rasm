"""Seeded draws, seamless noise tiles, and lens kernels."""

from fractions import Fraction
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
from scipy.signal import ZoomFFT
from scipy.special import ndtri
from scipy.stats import rankdata

from rasm.records import content_hash, ContentHash, NonNegative, Outcome

from ..color.colorimetry import observer
from ..color.processors import matching
from ..files.buffers import Depth, pixels
from ..geometry.frames import Raster
from ..geometry.lenses import Aperture

# --- [TYPES] ----------------------------------------------------------------------------

type Seed = Annotated[int, msgspec.Meta(ge=0, le=SEED_BOUND)]

# --- [CONSTANTS] ------------------------------------------------------------------------

SEED_BOUND: Final = 2 ** (numpy.finfo(numpy.float32).nmant + 1)

# --- [MODELS] ---------------------------------------------------------------------------


class Pupil(msgspec.Struct, frozen=True, kw_only=True):
    """Bladed iris with spectral diffraction of every ray."""

    iris: Aperture = Aperture(blades=6, rotation=math.pi / 6.0, roundness=0.0)
    squeeze: Annotated[float, msgspec.Meta(ge=1.0, le=2.0)] = 1.0
    core: NonNegative = 0.002

    def kernel(self, config: PyOpenColorIO.Config, data: Raster, *, camera: Raster) -> Outcome[Option[NDArray[numpy.float32]]]:
        """Returns spectral diffraction over `data` displacements in greater-camera-side shares, with aperture sampling from `camera`.

        Returns:
            RGB weights of shape (2 * height - 1, 2 * width - 1, 3) with unit channel sums, absent at zero core or a closed iris, or `FAILED` and `INVALID` faults.
        """
        match self.core, self.iris.obstruction:
            case (0.0, _) | (_, 1.0):
                return Ok(NOTHING)
            case _:
                pass
        height, width = data.shape
        shape = (2 * height - 1, 2 * width - 1, 3)
        rows = observer()
        side = 2 * next_fast_len(max(camera.shape))
        bounds = camera.bounds
        sampling = Fraction(1.22 * 550.0) / (Fraction(self.core) * max(Fraction(bounds.right) - Fraction(bounds.left), Fraction(bounds.top) - Fraction(bounds.bottom)) * side)
        bounds = data.bounds
        horizontal_sampling = sampling * (Fraction(bounds.right) - Fraction(bounds.left)) / width
        vertical_sampling = sampling * (Fraction(bounds.top) - Fraction(bounds.bottom)) / height
        edges = numpy.linspace(-1.0, 1.0, side + 1)
        pupil = self.iris.coverage(self.squeeze * edges, -edges)

        def axis(extent: int, frequency: Fraction) -> tuple[ZoomFFT, NDArray[numpy.float64]]:
            count = 2 * extent - 1
            step = float(frequency - round(frequency))
            first = float((-(extent - 1) * frequency) % 1)
            offsets = numpy.arange(-(extent - 1), extent, dtype=numpy.float64)
            phase = numpy.remainder(offsets * step + 0.5, 1.0) - 0.5
            footprint = numpy.asarray(
                numpy.sinc(offsets * float(frequency))
                if frequency <= 1
                else numpy.divide(numpy.sinc(phase) * phase * float(1 / frequency), offsets, out=numpy.ones_like(offsets), where=offsets != 0.0),
                dtype=numpy.float64,
            )
            return ZoomFFT(side, (first, first + count * step), m=count, fs=1.0), footprint

        def spread(wavelength: numpy.float64) -> NDArray[numpy.float64]:
            horizontal, xfootprint = axis(width, horizontal_sampling / int(wavelength))
            vertical, yfootprint = axis(height, vertical_sampling / int(wavelength))
            power = abs(vertical(horizontal(pupil, axis=1), axis=0) * yfootprint[:, None] * xfootprint[None, :]) ** 2
            return numpy.asarray(power / power.sum(), dtype=numpy.float64)

        return matching(config, PyOpenColorIO.ROLE_SCENE_LINEAR, rows[:, 1:]).map(
            lambda weights: Some(
                numpy.asarray(
                    sum((numpy.multiply.outer(spread(wavelength), weight) for wavelength, weight in zip(rows[:, 0].flat, weights)), start=numpy.zeros(shape, dtype=numpy.float64)), dtype=numpy.float32
                )
            )
        )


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
    """Returns `count` stable uniforms per integer key row and seed, each row seeding its own `SeedSequence` spawned from the draw stream."""
    rows = numpy.ascontiguousarray(keys, dtype=numpy.int64).reshape(len(keys), math.prod(keys.shape[1:])).view(numpy.uint64)
    return numpy.array([numpy.random.default_rng(numpy.random.SeedSequence((stream, seed), spawn_key=tuple(row))).random(count) for row in rows.tolist()], dtype=numpy.float64).reshape(
        len(keys), count
    )


# --- [TILES]


def gaussian_tile(generator: numpy.random.Generator, side: int, channels: int, deviation: float = 1.0) -> NDArray[numpy.float32]:
    """Returns a seamless `(side, side, channels)` tile of standardized normal draws low-pass filtered by a Gaussian of `deviation` pixels."""
    draw = generator.standard_normal((channels, side, side), dtype=numpy.float32)
    return _standardized(numpy.moveaxis(numpy.fft.irfft2(ndimage.fourier_gaussian(numpy.fft.rfft2(draw), sigma=(0.0, deviation, deviation), n=side), s=(side, side)), 0, -1))


def ranks(image: OpenImageIO.ImageBuf) -> Outcome[NDArray[numpy.float32]]:
    """Returns the first channel of a provider rank image (`ImageBufAlgo.bluenoise_image`) as centered unit ranks with rows bottom first."""
    return pixels(image, Depth.UINT16).map(lambda codes: (codes[::-1, :, :1].astype(numpy.float32) + 0.5) / float(codes[..., :1].size))


# --- [STATISTICS]


def _standardized(plane: NDArray[numpy.float32 | numpy.float64]) -> NDArray[numpy.float32]:
    """Shifts and scales each channel to zero mean and unit second moment."""
    centered = numpy.asarray(plane, dtype=numpy.float64) - numpy.mean(plane, axis=(0, 1), dtype=numpy.float64)
    return numpy.ascontiguousarray(centered / numpy.sqrt(numpy.mean(centered**2, axis=(0, 1))), dtype=numpy.float32)


def normal_scores(plane: NDArray[numpy.float32 | numpy.float64]) -> NDArray[numpy.float32]:
    """Maps each channel to standardized normal scores, averaging tied ranks."""
    values = numpy.asarray(plane.reshape(-1, plane.shape[-1]), dtype=numpy.float64)
    return _standardized(ndtri((rankdata(values, axis=0) - 0.5) / values.shape[0]).reshape(plane.shape))


def correlated(plane: NDArray[numpy.float32]) -> NDArray[numpy.float64]:
    """Returns per-channel mean products of width, height, diagonal, and antidiagonal neighbor pairs on a wrapped tile, one row per pair."""
    values = numpy.asarray(plane, dtype=numpy.float64)
    right, down = numpy.roll(values, -1, axis=1), numpy.roll(values, -1, axis=0)
    return numpy.stack([numpy.mean(pair, axis=(0, 1)) for pair in (values * right, values * down, values * numpy.roll(right, -1, axis=0), right * down)])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SEED_BOUND", "Pupil", "Seed", "Specks", "correlated", "gaussian_tile", "normal_scores", "ranks", "rng", "stream", "uniforms"]
