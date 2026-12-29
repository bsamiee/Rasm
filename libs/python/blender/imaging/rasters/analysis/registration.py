"""Pictures of one thing laid over each other: how much nearer each was taken than the first, and where two of them show the same part."""

from collections.abc import Iterable
from itertools import accumulate, pairwise, starmap
import math
from operator import mul
from typing import Final, Self

import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import map_coordinates

# --- [VALUES] ---------------------------------------------------------------------------

_RADII: Final = 256
_ANGLES: Final = 180
_TILT: Final = 6
_LEAST: Final = 0.25

# --- [TYPES] ----------------------------------------------------------------------------


class Registration(msgspec.Struct, frozen=True, kw_only=True):
    """How a second picture lies over a first of the same size, both measured from their middle in their own widths, to the right and down.

    What the first shows at a place, the second shows at `scale` times the sum of that place and `shift`. `agreement` is the
    correlation of their lightness where both hold it, near 1 for one thing and under 0.5 for two.
    """

    scale: float
    shift: tuple[float, float]
    agreement: float

    @classmethod
    def of(cls, first: NDArray[numpy.float32 | numpy.float64], second: NDArray[numpy.float32 | numpy.float64], /) -> Self:
        """Lays two planes of lightness of one size over each other, up to half their width apart and about two times as near."""
        size, scale = numpy.array(first.shape), _nearer(_spectrum(first), _spectrum(second))
        target = numpy.asarray(second, dtype=numpy.float64)
        middle = (size - 1.0).reshape(2, 1, 1) / 2.0
        places, window = numpy.indices(first.shape) - middle, numpy.multiply.outer(*map(numpy.hanning, first.shape))

        def seen(shift: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
            return map_coordinates(target, scale * (places + shift.reshape(2, 1, 1)) + middle, order=1, cval=numpy.nan)

        def spectrum(plane: NDArray[numpy.float64], /) -> NDArray[numpy.complex128]:
            return numpy.fft.rfft2(numpy.nan_to_num(plane - numpy.nanmean(plane)) * window)

        shared = spectrum(numpy.asarray(first, dtype=numpy.float64)).conj() * spectrum(seen(numpy.zeros(2)))
        agreed = numpy.fft.irfft2(shared / (numpy.abs(shared) ** 0.8 + 1e-9), first.shape)
        peak = numpy.array(numpy.unravel_index(agreed.argmax(), first.shape))
        around = numpy.array([[agreed[tuple((peak + step * axis) % size)] for step in (-1, 0, 1)] for axis in numpy.eye(2, dtype=int)])
        between = 0.5 * (around[:, 0] - around[:, 2]) / numpy.minimum(around[:, 0] - 2.0 * around[:, 1] + around[:, 2], -1e-12)
        down, right = shift = (peak + size // 2) % size - size // 2 + between
        laid = seen(shift)
        held = numpy.isfinite(laid)
        one, two = first[held], laid[held]
        agreement = float(numpy.corrcoef(one, two)[0, 1]) if held.mean() >= _LEAST and min(float(one.std()), float(two.std())) > 0.0 else 0.0
        return cls(scale=scale, shift=(float(right) / first.shape[1], float(down) / first.shape[1]), agreement=agreement)

    def overlap(self, first: NDArray[numpy.float64], second: NDArray[numpy.float64], /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Cuts two rectangles, each by its first and last corner, to what both hold, and answers with that part as either picture measures it."""
        moved = second / self.scale - self.shift
        part = numpy.stack((numpy.maximum(first[0], moved[0]), numpy.minimum(first[1], moved[1])))
        return part, self.scale * (part + self.shift)


# --- [OPERATIONS] -----------------------------------------------------------------------


def magnified(planes: Iterable[NDArray[numpy.float32 | numpy.float64]], /) -> tuple[float, ...]:
    """Finds how many times larger a thing stands in each plane of lightness than in the first.

    A shift between two planes and a turn of up to 6 degrees leave the answer as it is. Neighbors can differ up to
    about two times, and a side of 256 pixels or more tells them to a part in a hundred.

    Returns:
        One factor for each plane, 1 for the first.
    """
    return tuple(accumulate(starmap(_nearer, pairwise(map(_spectrum, planes))), mul, initial=1.0))


def _spectrum(plane: NDArray[numpy.float32 | numpy.float64], /) -> tuple[NDArray[numpy.float64], float]:
    """Strength of each frequency of the middle square by its angle and the logarithm of its radius, which a shift leaves alone and a scale moves along the radius, with the step between two radii."""
    side = min(plane.shape)
    top, left = ((count - side) // 2 for count in plane.shape)
    square, window = plane[top : top + side, left : left + side], numpy.hanning(side)
    strength = numpy.abs(numpy.fft.fftshift(numpy.fft.fft2((square - square.mean()) * window[:, None] * window)))
    radii, angles = numpy.geomspace(side / 32.0, side / 2.0 - 1.0, _RADII), numpy.linspace(0.0, math.pi, _ANGLES, endpoint=False)[:, None]
    polar = map_coordinates(numpy.log1p(strength), numpy.stack((side // 2 + radii * numpy.sin(angles), side // 2 + radii * numpy.cos(angles))), order=1)
    return (polar - polar.mean(0)) * numpy.hanning(_RADII), math.log(radii[1] / radii[0])


def _nearer(first: tuple[NDArray[numpy.float64], float], second: tuple[NDArray[numpy.float64], float], /) -> float:
    """Factor between two spectra, where they agree best along the radius within a small turn, read between two radii."""
    size = _ANGLES, 2 * _RADII
    shared = numpy.fft.rfft2(first[0], size) * numpy.fft.rfft2(second[0], size).conj()
    agreed = numpy.fft.irfft2(shared / (numpy.abs(shared) ** 0.8 + 1e-9), size)
    along = numpy.concatenate((agreed[:_TILT], agreed[-_TILT:])).max(0)
    lags = numpy.arange(-_RADII // 2, _RADII // 2)
    lag = int(lags[along[lags].argmax()])
    before, best, after = (float(along[lag + step]) for step in (-1, 0, 1))
    return math.exp((lag + 0.5 * (before - after) / min(before - 2.0 * best + after, -1e-12)) * first[1])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Registration", "magnified"]
