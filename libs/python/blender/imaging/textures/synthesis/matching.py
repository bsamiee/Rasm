"""Search of every exemplar, in every orientation a patch may take, for the window that fits what surrounds it."""

from collections.abc import Sequence
from itertools import accumulate
import math
from typing import Final, Self

import msgspec
import numpy
from numpy.typing import NDArray
from scipy.fft import irfft2, next_fast_len, rfft2

from rasm.textures.materials.listing import Plane, Transform
from rasm.textures.synthesis.exemplars import Grid, Placement

# --- [VALUES] ---------------------------------------------------------------------------

_SHRUNK: Final = 4
_SEARCHED: Final = 4

# --- [TYPES] ----------------------------------------------------------------------------


class Orientation(msgspec.Struct, frozen=True, eq=False):
    """One exemplar turned one way: its rows and columns then, and its first texel among all of them."""

    source: int
    derivative: tuple[tuple[float, float], tuple[float, float]]
    shape: tuple[int, int]
    start: int


class Surroundings(msgspec.Struct, frozen=True, eq=False):
    """What a window asks of a patch.

    - `values`: Features already around it, weighed texel by texel by `shared`
    - `wanted`: Features a guide asks for, weighed lane by lane by `painted`
    - `needed`: Texels the patch has to cover
    """

    values: Plane
    shared: Plane
    wanted: Plane
    painted: Plane
    needed: NDArray[numpy.bool]

    @property
    def shrunk(self) -> Self:
        """The same window at the size orientations are ranked at."""
        painted = _shrunk(self.painted)
        shared = _shrunk(self.shared[..., None])
        values, wanted = _shrunk(self.values * self.shared[..., None]) / numpy.maximum(shared, 1e-6), _shrunk(self.wanted * self.painted) / numpy.maximum(painted, 1e-6)
        return type(self)(values, shared[..., 0], wanted, painted, _shrunk(self.needed[..., None])[..., 0] == 1.0)


class Fit(msgspec.Struct, frozen=True):
    """A place in an oriented exemplar, the top left texel of the patch there."""

    orientation: int
    row: int
    column: int


class Candidates(msgspec.Struct, frozen=True, eq=False):
    """Oriented exemplars laid out one after the other, each texel with its features, guided features, and the exemplar texel it shows."""

    orientations: tuple[Orientation, ...]
    values: Plane
    guided: Plane
    usable: NDArray[numpy.bool]
    texels: NDArray[numpy.intp]
    relief: bool
    searched: int
    _size: tuple[int, int]
    _spectra: tuple[NDArray[numpy.complex64], ...]
    _rough: "Candidates | None"

    @classmethod
    def of(cls, grids: Sequence[Grid], guided: Sequence[Plane], turns: Sequence[tuple[Placement, ...]], held: Sequence[Placement], /, *, axes: int, relief: bool) -> Self:
        """Turns each exemplar every way it may be used. `held` patches bring their own orientation, which no search reads.

        The first two guided features are a moment at twice an angle where `axes` is 2, and turn with the patch.

        Returns:
            Every orientation laid out for the search, the held ones last.
        """
        starts = tuple(accumulate((grid.usable.size for grid in grids), initial=0))

        def oriented(way: Placement, /) -> tuple[tuple[int, int], Plane, Plane, NDArray[numpy.bool], NDArray[numpy.intp]]:
            grid = grids[way.source]
            size = numpy.asarray(grid.usable.shape)
            rows, columns = (numpy.rint(abs(numpy.linalg.inv(way.jacobian)[::-1, ::-1]) @ (size - 1)).astype(int) + 1).tolist()
            down, across = numpy.indices((rows, columns)).reshape(2, -1)
            middle = Placement(source=way.source, of=(size[1] / 2.0, size[0] / 2.0), at=(columns / 2.0, rows / 2.0), derivative=way.derivative)
            located = middle.located(down, across, 1.0, (2.0 * columns, 2.0 * rows))
            values, usable = grid.under(located)
            shown, _ = Grid(guided[way.source], grid.usable, grid.periodic).under(located)
            nearest = numpy.rint(located).astype(numpy.intp).T.clip(0, size - 1)
            turned = numpy.concatenate((middle.carried(Transform.MOMENT, shown[:, :axes]), shown[:, axes:]), axis=1) if axes else shown
            return (rows, columns), values, turned, usable, starts[way.source] + nearest[:, 0] * size[1] + nearest[:, 1]

        ways = (*(way for group in turns for way in group), *held)
        shapes, values, shown, usable, texels = zip(*map(oriented, ways), strict=True)
        begins = accumulate((rows * columns for rows, columns in shapes), initial=0)
        orientations = tuple(Orientation(way.source, way.derivative, shape, begin) for way, shape, begin in zip(ways, shapes, begins))
        searched = sum(map(len, turns))

        size = (next_fast_len(max(shape[0] for shape in shapes[:searched]), real=True), next_fast_len(max(shape[1] for shape in shapes[:searched]), real=True))

        def spectrum(shape: tuple[int, int], features: Plane, guides: Plane, held: NDArray[numpy.bool], /) -> NDArray[numpy.complex64]:
            lanes = numpy.concatenate((features, numpy.square(features).sum(axis=1, keepdims=True), numpy.ones((len(held), 1)), guides, numpy.square(guides)), axis=1) * held[:, None]
            lanes[:, features.shape[1] + 1] = ~held
            return numpy.asarray(rfft2(numpy.moveaxis(lanes.reshape(*shape, -1), -1, 0).astype(numpy.float32), s=size, workers=-1), numpy.complex64)

        spectra = tuple(map(spectrum, shapes[:searched], values, shown, usable))
        smaller = [Grid(_shrunk(grid.values), _shrunk(grid.usable[..., None])[..., 0] == 1.0, grid.periodic) for grid in grids] if searched > 2 * _SEARCHED and min(size) >= 32 * _SHRUNK else []
        rough = cls.of(smaller, [_shrunk(plane) for plane in guided], turns, (), axes=axes, relief=relief) if smaller and all(grid.usable.any() for grid in smaller) else None
        return cls(orientations, numpy.concatenate(values), numpy.concatenate(shown), numpy.concatenate(usable), numpy.concatenate(texels), relief, searched, size, spectra, rough)

    def under(self, fit: Fit, shape: tuple[int, int], /) -> NDArray[numpy.intp]:
        """Index of every texel of a window laid at a fit."""
        chosen = self.orientations[fit.orientation]
        rows, columns = numpy.ogrid[: shape[0], : shape[1]]
        return chosen.start + (fit.row + rows) * chosen.shape[1] + fit.column + columns

    def mismatches(self, window: Surroundings, guidance: float, /) -> list[Plane | None]:
        """Compares a window with every place of each searched orientation, heights up to one shift.

        Returns:
            Mean squared distance by the top left texel, absent where the window is larger than the exemplar. A place that leaves needed texels uncovered costs far more than any mismatch.
        """
        rough = None if self._rough is None or min(window.shared.shape) < 4 * _SHRUNK else self._rough.mismatches(window.shrunk, guidance)
        ranks = numpy.zeros(self.searched) if rough is None else numpy.asarray([math.inf if cost is None else float(cost.min()) for cost in rough])
        likely = set(numpy.argsort(ranks, stable=True)[: self.searched if rough is None else _SEARCHED].tolist())
        rows, columns = window.shared.shape
        mass = max(float(window.shared.sum()), 1e-6)
        lanes, guides = window.values.shape[2], window.wanted.shape[2]
        asked = window.painted * window.wanted
        stack = numpy.concatenate((window.values * window.shared[..., None], window.shared[..., None], window.needed[..., None], asked, window.painted), axis=2)
        layers = numpy.moveaxis(stack, -1, 0).astype(numpy.float32)
        own = float((window.shared[..., None] * numpy.square(window.values)).sum())
        level = float((window.shared * window.values[..., 0]).sum()) if self.relief else 0.0
        aim = float((asked * window.wanted).sum())
        seen = numpy.conj(rfft2(layers, s=self._size, workers=-1))

        def found(number: int, orientation: Orientation, spectra: NDArray[numpy.complex64], /) -> Plane | None:
            if number not in likely or rows > orientation.shape[0] or columns > orientation.shape[1]:
                return None
            split = lanes + 2
            squares = seen[lanes] * spectra[lanes] - 2.0 * (seen[:lanes] * spectra[:lanes]).sum(axis=0)
            bare = seen[lanes + 1] * spectra[lanes + 1]
            shift = seen[lanes] * spectra[0]
            steer = (seen[split + guides :] * spectra[split + guides :] - 2.0 * seen[split : split + guides] * spectra[split : split + guides]).sum(axis=0)
            places = numpy.s_[:, : orientation.shape[0] - rows + 1, : orientation.shape[1] - columns + 1]
            apart, uncovered, heights, aside = irfft2(numpy.stack((squares, bare, shift, steer)), s=self._size, workers=-1)[places]
            leveled = numpy.square(level - heights) / mass if self.relief else 0.0
            return numpy.asarray(
                numpy.maximum(apart + own - leveled, 0.0) / mass + guidance * numpy.maximum(aside + aim, 0.0) / window.shared.size + 100.0 * numpy.rint(uncovered) / window.shared.size, numpy.float32
            )

        return [found(number, orientation, spectra) for number, (orientation, spectra) in enumerate(zip(self.orientations, self._spectra))]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _shrunk(plane: Plane | NDArray[numpy.bool], /) -> Plane:
    rows, columns, lanes = plane.shape[0] // _SHRUNK, plane.shape[1] // _SHRUNK, plane.shape[2]
    return plane[: rows * _SHRUNK, : columns * _SHRUNK].reshape(rows, _SHRUNK, columns, _SHRUNK, lanes).mean(axis=(1, 3), dtype=numpy.float32)


def spacing(grid: Grid, /) -> tuple[tuple[float, float], tuple[float | None, float | None]]:
    """Reads an exemplar against itself shifted along its rows and its columns.

    Returns:
        Texels down and across over which it stays alike, and those after which it repeats, absent for an axis without a repeat.
    """
    held = grid.usable
    mean = grid.values[held].mean(axis=0)
    centered = numpy.where(held[..., None], grid.values - mean, 0.0)
    size = tuple(next_fast_len(2 * extent, real=True) for extent in held.shape)
    spectra = rfft2(numpy.moveaxis(centered, -1, 0), s=size, workers=-1)
    shown = rfft2(held.astype(numpy.float64), s=size, workers=-1)
    power = (numpy.square(spectra.real) + numpy.square(spectra.imag)).sum(axis=0)
    pairs = irfft2(numpy.square(shown.real) + numpy.square(shown.imag), s=size)
    alike = irfft2(power, s=size) / numpy.maximum(pairs, 1.0)
    alike /= max(float(alike[0, 0]), 1e-12)

    def read(line: Plane, /) -> tuple[float, float | None]:
        half = line[: max(4, 2 * len(line) // 3)]
        near = next(iter(numpy.flatnonzero(half < 1.0 / math.e)), len(half) // 4)
        peaks = numpy.flatnonzero((half[1:-1] > half[:-2]) & (half[1:-1] >= half[2:])) + 1
        lows = numpy.minimum.accumulate(half)
        strong = peaks[(half[peaks] > 0.3) & (half[peaks] - lows[peaks] > 0.25)]
        if not len(strong):
            return float(near), None
        first = float(strong[half[strong] >= 0.85 * half[strong].max()][0])
        for turn in range(2, int(len(half) / first)):
            around = numpy.arange(max(1, round(turn * first) - 2), min(len(half), round(turn * first) + 3))
            if len(around) and half[around].max() > 0.3:
                first = float(around[half[around].argmax()]) / turn
        return float(near), first

    (tall, rising), (wide, running) = read(alike[: held.shape[0], 0]), read(alike[0, : held.shape[1]])
    return (tall, wide), (rising, running)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
