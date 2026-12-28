"""Rectangles, pixel rasters, and quads from the bottom left, projective homographies, ST maps, filtered warps, and slopes and samples of a field."""

from bisect import bisect_left, bisect_right
from collections.abc import Callable
import math
from typing import Literal, Self

from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
from scipy.ndimage import map_coordinates

from rasm.rasters.files.buffers import checked, pixels
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count, Finite
from rasm.records.structs import ArrayRecord

# --- [TYPES] ----------------------------------------------------------------------------


class Rectangle(msgspec.Struct, frozen=True, kw_only=True):
    """Rectangle sides from the bottom left, in frame shares or in a field's own coordinates, left at most right and bottom at most top, the unit frame by default."""

    left: Finite = 0.0
    bottom: Finite = 0.0
    right: Finite = 1.0
    top: Finite = 1.0

    def __post_init__(self) -> None:
        """Refuses sides out of order."""
        match self:
            case Rectangle(left=left, right=right, bottom=bottom, top=top) if left > right or bottom > top:
                message = f"sides out of order, left {left:g} and right {right:g}, bottom {bottom:g} and top {top:g}"
                raise ValueError(message)
            case _:
                return

    @classmethod
    def bounding(cls, points: NDArray[numpy.float64]) -> Self:
        """Returns rectangle spanning the first two components of `points`."""
        corners = points[..., :2].reshape(-1, 2)
        (left, bottom), (right, top) = corners.min(axis=0), corners.max(axis=0)
        return cls(left=float(left), bottom=float(bottom), right=float(right), top=float(top))

    def window(self, height: int, width: int) -> tuple["slice[int, int, None]", "slice[int, int, None]"]:
        """Returns row and column slices of a top-first plane holding the pixels whose centers lie strictly inside, intersected with the frame."""

        def span(extent: int, low: float, high: float, center: Callable[[int], float]) -> "slice[int, int, None]":
            indices = range(extent)
            start = bisect_right(indices, low, key=center)
            return numpy.s_[start : bisect_left(indices, high, lo=start, key=center)]

        return span(height, -self.top, -self.bottom, lambda row: (row + 0.5) / height - 1.0), span(width, self.left, self.right, lambda column: (column + 0.5) / width)

    def mask(self, height: int, width: int) -> NDArray[numpy.bool]:
        """Returns the top-first plane mask of the pixels `window` holds."""
        held = numpy.zeros((height, width), dtype=numpy.bool)
        held[self.window(height, width)] = True
        return held


class Raster(msgspec.Struct, frozen=True, kw_only=True):
    """Pixel rows and columns splitting a positive-area global rectangle, rows top first."""

    bounds: Rectangle
    shape: tuple[Count, Count]

    def __post_init__(self) -> None:
        """Refuses a rectangle with no width or height."""
        match self.bounds:
            case Rectangle(left=left, right=right, bottom=bottom, top=top) if left == right or bottom == top:
                message = f"bounds without an area, left {left:g} and right {right:g}, bottom {bottom:g} and top {top:g}"
                raise ValueError(message)
            case _:
                return

    @property
    def step(self) -> NDArray[numpy.float64]:
        """Pixel width and height."""
        return numpy.divide(_size(self.bounds), self.shape[::-1])

    @property
    def corners(self) -> NDArray[numpy.float64]:
        """Bottom-left corner of each pixel as `(rows, columns, 2)`."""
        return self._grid(0.0, 1.0)

    @property
    def centers(self) -> NDArray[numpy.float64]:
        """Center of each pixel as `(rows, columns, 2)`."""
        return self._grid(0.5, 0.5)

    def _grid(self, across: float, down: float) -> NDArray[numpy.float64]:
        x, y = self.axes(across, down)
        return numpy.stack(numpy.broadcast_arrays(x, y[:, None]), axis=-1)

    def axes(self, across: float, down: float, /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Returns global column and row positions at fractional pixel offsets from the top left."""
        rows, columns = self.shape
        width, height = _size(self.bounds)
        return self.bounds.left + (numpy.arange(columns) + across) / columns * width, self.bounds.top - (numpy.arange(rows) + down) / rows * height


class Quad(msgspec.Struct, frozen=True, kw_only=True):
    """Image quad corners clockwise from top left."""

    corners: tuple[tuple[Finite, Finite], tuple[Finite, Finite], tuple[Finite, Finite], tuple[Finite, Finite]] = ((0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0))

    @classmethod
    def of(cls, samples: NDArray[numpy.float64]) -> Self:
        """Reads corners from first two components of the first four samples."""
        first, second, third, fourth = ((float(row[0]), float(row[1])) for row in samples[:4])
        return cls(corners=(first, second, third, fourth))

    @classmethod
    def of_rectangle(cls, region: Rectangle) -> Self:
        """Returns corners of an axis-aligned frame rectangle."""
        return cls(corners=((region.left, region.top), (region.right, region.top), (region.right, region.bottom), (region.left, region.bottom)))

    @property
    def samples(self) -> NDArray[numpy.float64]:
        """Corner positions with unit coverage clockwise from top left."""
        return numpy.array([(*corner, 1.0) for corner in self.corners])

    @property
    def convex(self) -> bool:
        """Whether every corner turn shares one sign."""
        corners = self.samples[:, :2]
        edges = numpy.roll(corners, -1, axis=0) - corners
        following = numpy.roll(edges, -1, axis=0)
        turns = edges[:, 0] * following[:, 1] - edges[:, 1] * following[:, 0]
        return bool((turns > 0.0).all() or (turns < 0.0).all())


class Homography(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Projective map from the unit plane onto a strictly convex quad, homogeneous scale one at the plane origin."""

    quad: Quad
    matrix: NDArray[numpy.float64]

    @classmethod
    def of(cls, quad: Quad) -> Outcome[Option[Self]]:
        """Returns the unit-square projective map of `quad`, absent for a nonconvex quad, `OUTSIDE` fault when singular."""
        if not quad.convex:
            return Ok(NOTHING)
        upper_left, upper_right, lower_right, origin = numpy.asarray(quad.corners)
        edges = numpy.stack((lower_right, upper_left), axis=1)
        try:
            gradient = numpy.linalg.solve(edges - upper_right[:, None], (upper_right - upper_left) - (lower_right - origin))
        except numpy.linalg.LinAlgError as error:
            return Error(Fault.of(Reason.OUTSIDE, cls, (quad.corners, error), member="corners of a projective quad"))
        solved = numpy.block([[edges * (1.0 + gradient) - origin[:, None], origin[:, None]], [gradient[None, :], numpy.ones((1, 1))]])
        if not numpy.isfinite(solved).all():
            return Error(Fault.of(Reason.OUTSIDE, cls, (quad.corners, solved), member="corners of a projective quad"))
        return Ok(Some(cls(quad=quad, matrix=solved)))

    def to_image(self, samples: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        """Maps plane samples to image, zero coverage beyond vanishing line."""
        return _projected(self.matrix, samples)

    def proportion(self, width: float, height: float, /, *, relative_focal_length: float | None = None) -> float:
        """Tells the shape of the rectangle a lens saw as this quad of a picture so many pixels wide and high.

        Give the focal length in units of the longer image side for an uncropped frame. Otherwise
        two sides of a rectangle meet squarely, which tells the focal length as far as both lean away from the lens.
        Where only one does, as on a wall seen from the street, or none, corners a hand put a pixel off would tell any
        length at all. So one of 0.75 of the longer side of the picture counts beside it, by twentieths of the sides.

        Returns:
            Its width over its height.
        """
        depths = self.matrix[2, :2]
        runs = (self.matrix[:2, :2].T - depths[:, None] / 2.0) * (width, height) / max(width, height)
        lengths = numpy.linalg.vector_norm(runs, axis=1)
        if relative_focal_length is None or not 0.0 < relative_focal_length < math.inf:
            lean, doubt = float(runs[0] @ runs[1]), (0.05 * float(lengths.prod())) ** 2
            relative_focal_length = 1.0 / math.sqrt(max(0.01, (doubt * 0.75**-2 - lean * float(depths.prod())) / (doubt + lean**2)))
        across, up = numpy.hypot(lengths, depths * relative_focal_length)
        return float(across / up)

    def to_plane(self, samples: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        """Maps image samples to plane, zero coverage beyond vanishing line."""
        return _projected(numpy.asarray(numpy.linalg.inv(self.matrix), dtype=numpy.float64), samples)


class StMap(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Source positions with coverage in blue and alpha, rows top first, sampled past each source edge by its OIIO wrap."""

    plane: NDArray[numpy.float32]
    extension: tuple[OpenImageIO.Wrap, OpenImageIO.Wrap]

    @classmethod
    def of(cls, mapped: NDArray[numpy.float64], extension: tuple[OpenImageIO.Wrap, OpenImageIO.Wrap], *, source_size: tuple[int, int]) -> Self:
        """Returns map of `(rows, columns, 3)` source positions with coverage, folding each axis at source texel centers."""
        x, y = (_folded(mapped[..., axis], size, mode) for axis, (size, mode) in enumerate(zip(source_size, extension, strict=False)))
        coverage = mapped[..., 2] * x[1] * y[1]
        return cls(plane=numpy.ascontiguousarray(numpy.stack((x[0], y[0], coverage, coverage), axis=-1, dtype=numpy.float32)), extension=extension)

    @classmethod
    def bake(
        cls,
        width: int,
        height: int,
        mapping: Callable[[NDArray[numpy.float64]], NDArray[numpy.float64]],
        extension: tuple[OpenImageIO.Wrap, OpenImageIO.Wrap] = (OpenImageIO.Wrap.Black, OpenImageIO.Wrap.Black),
        *,
        source_size: tuple[int, int],
    ) -> Self:
        """Evaluates `mapping` once over output texel centers with unit coverage."""
        x, y = Raster(bounds=Rectangle(), shape=(height, width)).axes(0.5, 0.5)
        samples = numpy.stack(numpy.broadcast_arrays(x, y[:, None], 1.0), axis=-1)
        return cls.of(mapping(samples), extension, source_size=source_size)

    def warp(self, plane: NDArray[numpy.float32], *, filtername: str = "triangle", filterwidth: float = 2.0) -> Outcome[NDArray[numpy.float32]]:
        """Returns `plane` warped through filter, weighted by coverage."""
        height, width, channels = plane.shape
        x, y = self.extension
        border = math.ceil(filterwidth / 2.0)
        padding: dict[OpenImageIO.Wrap, Literal["wrap", "symmetric", "edge"]] = {OpenImageIO.Wrap.Periodic: "wrap", OpenImageIO.Wrap.Mirror: "symmetric", OpenImageIO.Wrap.Clamp: "edge"}
        margin = numpy.array((border, border, 0.0))
        size = numpy.array((width, height, 1.0))
        source = OpenImageIO.ImageBuf(
            numpy.pad(numpy.pad(plane, ((0, 0), (border, border), (0, 0)), mode=padding.get(x, "constant")), ((border, border), (0, 0), (0, 0)), mode=padding.get(y, "constant"))
        )
        st = OpenImageIO.ImageBuf(numpy.ascontiguousarray((self.plane[..., :3] * size + margin) / (size + 2.0 * margin), dtype=numpy.float32))
        roi = OpenImageIO.ROI(0, self.plane.shape[1], 0, self.plane.shape[0], 0, 1, 0, channels)
        return (
            checked(OpenImageIO.ImageBufAlgo.st_warp(source, st, filtername, filterwidth, flip_t=True, roi=roi))
            .bind(pixels)
            .map(lambda warped: numpy.multiply(warped, self.plane[..., 2:3], out=warped))
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _size(bounds: Rectangle) -> tuple[float, float]:
    return bounds.right - bounds.left, bounds.top - bounds.bottom


def _folded(position: NDArray[numpy.float64], size: int, mode: OpenImageIO.Wrap) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64] | float]:
    if mode == OpenImageIO.Wrap.Periodic:
        return numpy.mod(position, 1.0), 1.0
    center = 0.5 / size
    if mode == OpenImageIO.Wrap.Mirror:
        return numpy.clip(1.0 - numpy.abs(numpy.mod(position, 2.0) - 1.0), center, 1.0 - center), 1.0
    coverage = 1.0 if mode == OpenImageIO.Wrap.Clamp else numpy.clip(numpy.minimum(position, 1.0 - position) * size + 0.5, 0.0, 1.0)
    return numpy.clip(position, center, 1.0 - center), coverage


@numpy.errstate(over="ignore")
def _projected(matrix: NDArray[numpy.float64], samples: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Projects homogeneous `(..., 3)` samples through `matrix`, dropping points beyond the vanishing line."""
    finite = numpy.isfinite(samples[..., :2]).all(axis=-1, keepdims=True)
    homogeneous = numpy.where(finite, samples[..., :2], 0.0) @ matrix[:, :2].T + matrix[:, 2]
    near = finite & (homogeneous[..., 2:] > 0.0)
    planar = numpy.divide(homogeneous[..., :2], homogeneous[..., 2:], out=numpy.zeros_like(homogeneous[..., :2]), where=near)
    covered = near & numpy.isfinite(planar).all(axis=-1, keepdims=True)
    return numpy.concatenate((numpy.where(covered, planar, 0.0), numpy.where(covered, samples[..., 2:], 0.0)), axis=-1)


def unit_vectors[V: numpy.float32 | numpy.float64](vectors: NDArray[V], /, *, minimum: float = 0.0) -> NDArray[V]:
    """Normalizes vectors along the last axis, scaling lengths below `minimum` by its reciprocal."""
    lengths = numpy.linalg.vector_norm(vectors, axis=-1, keepdims=True)
    return numpy.asarray(vectors / (numpy.maximum(lengths, minimum) if minimum else lengths), dtype=vectors.dtype)


def slope[P: (numpy.float32, numpy.float64)](
    plane: NDArray[P], step: "tuple[float, float] | NDArray[numpy.float64]", /, *, covered: NDArray[numpy.bool] | None = None, periodic: tuple[bool, bool] = (False, False)
) -> NDArray[P]:
    """Finds how far a field rises for each unit to the right and down, from the covered pixels beside each one.

    Args:
        plane: Rows and columns of values, the top row first.
        step: Width and height of a pixel, as `Raster.step` has them.
        covered: Pixels that hold a value, every one by default.
        periodic: Whether the rows, and the columns, go on at the opposite side.

    Returns:
        Both slopes of each pixel, 0 along a way where no neighbor is covered.
    """
    held = numpy.ones(plane.shape, dtype=numpy.bool) if covered is None else covered

    def risen(axis: int, /) -> NDArray[P]:
        places, size = numpy.arange(plane.shape[axis]), plane.shape[axis]

        def beside(way: int, /) -> tuple[NDArray[P], NDArray[numpy.bool]]:
            inside = numpy.expand_dims((places + way == (places + way) % size) | periodic[axis], 1 - axis)
            return way * (numpy.take(plane, places + way, axis=axis, mode="wrap") - plane), numpy.take(held, places + way, axis=axis, mode="wrap") & inside

        (ahead, reached), (behind, left) = beside(1), beside(-1)
        distance = float(step[1 - axis]) * numpy.maximum(1.0, reached.astype(plane.dtype) + left)
        return numpy.asarray((ahead * reached + behind * left) / distance, dtype=plane.dtype)

    return numpy.stack((risen(1), risen(0)), axis=-1, dtype=plane.dtype)


def tapped(plane: NDArray[numpy.float64], raster: Raster, points: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Returns bilinear samples of a scalar `plane` over `raster` at global `(..., 2)` points, edges extended."""
    centers = (points - (raster.bounds.left, raster.bounds.top)) / (raster.step * (1.0, -1.0)) - 0.5
    return map_coordinates(plane, centers.reshape(-1, 2).T[::-1], order=1, mode="nearest", prefilter=False).reshape(points.shape[:-1])


def resampled(plane: NDArray[numpy.float32], source: Raster, target: Raster, /, *, filtername: str = "triangle", filterwidth: float = 2.0) -> Outcome[NDArray[numpy.float32]]:
    """Reads a `plane` covering `source` on the pixels of `target`, edges extended and detail finer than a target pixel filtered out."""
    height, width = target.shape
    across, down = source.step / target.step
    left, top = (source.bounds.left - target.bounds.left) / target.step[0], (target.bounds.top - source.bounds.top) / target.step[1]
    transform = tuple(map(float, (across, 0.0, 0.0, 0.0, down, 0.0, left, top, 1.0)))
    roi = OpenImageIO.ROI(0, width, 0, height, 0, 1, 0, plane.shape[2])
    return checked(OpenImageIO.ImageBufAlgo.warp(OpenImageIO.ImageBuf(numpy.ascontiguousarray(plane)), transform, filtername, filterwidth, wrap="clamp", roi=roi)).bind(pixels)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Homography", "Quad", "Raster", "Rectangle", "StMap", "resampled", "slope", "tapped", "unit_vectors"]
