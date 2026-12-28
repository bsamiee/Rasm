"""Pictures of one thing laid over each other: how much nearer each was taken than the first, wherever the camera pointed."""

from collections.abc import Iterable
from itertools import accumulate, pairwise, starmap
import math
from typing import Final

import numpy
from numpy.typing import NDArray
from scipy.ndimage import map_coordinates

# --- [VALUES] ---------------------------------------------------------------------------

_RADII: Final = 256
_ANGLES: Final = 180
_TILT: Final = 6

# --- [OPERATIONS] -----------------------------------------------------------------------


def magnified(planes: Iterable[NDArray[numpy.float32 | numpy.float64]], /) -> tuple[float, ...]:
    """Finds how many times larger a thing stands in each plane of lightness than in the first.

    A shift between two planes and a turn of up to 6 degrees leave the answer as it is. Neighbors can differ up to
    about two times, and a side of 256 pixels or more tells them to a part in a hundred.

    Returns:
        One factor for each plane, 1 for the first.
    """
    return tuple(accumulate(starmap(_nearer, pairwise(map(_spectrum, planes))), lambda held, step: held * step, initial=1.0))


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

__all__ = ["magnified"]
