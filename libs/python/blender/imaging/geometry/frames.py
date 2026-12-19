"""Rectangles, pixel rasters, and quads from the bottom left, exact 8x8 DLT projective homographies, ST maps, filtered warps, and displacement through smoothed, sloped, and tapped fields."""

from collections.abc import Callable
import math
from typing import Literal, Self

from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
from scipy.ndimage import gaussian_filter, map_coordinates, sobel

from rasm.records.faults import Fault, joined, Outcome, Reason
from rasm.records.fields import Count, Finite

from ..files.buffers import checked, Frozen, pixels

# --- [MODELS] ---------------------------------------------------------------------------


class Region(msgspec.Struct, frozen=True, kw_only=True):
    """Rectangle sides from the bottom left, in frame shares or in a field's own coordinates, left at most right and bottom at most top, the unit frame by default."""

    left: Finite = 0.0
    bottom: Finite = 0.0
    right: Finite = 1.0
    top: Finite = 1.0

    def __post_init__(self) -> None:
        """Refuses sides out of order."""
        match self:
            case Region(left=left, right=right, bottom=bottom, top=top) if left > right or bottom > top:
                raise ValueError(self)

    @classmethod
    def bounding(cls, points: NDArray[numpy.float64]) -> Self:
        """Returns rectangle spanning the first two components of `points`."""
        corners = points[..., :2].reshape(-1, 2)
        (left, bottom), (right, top) = corners.min(axis=0), corners.max(axis=0)
        return cls(left=float(left), bottom=float(bottom), right=float(right), top=float(top))

    def window(self, height: int, width: int) -> tuple["slice[int, int, None]", "slice[int, int, None]"]:
        """Returns row and column slices of a top-first plane holding the pixels whose centers lie strictly inside, intersected with the frame."""

        def span(low: float, high: float, extent: int) -> "slice[int, int, None]":
            start = min(max(math.floor(low * extent - 0.5) + 1, 0), extent)
            return numpy.s_[start : min(max(math.ceil(high * extent - 0.5), start), extent)]

        return span(1.0 - self.top, 1.0 - self.bottom, height), span(self.left, self.right, width)

    def mask(self, height: int, width: int) -> NDArray[numpy.bool]:
        """Returns the top-first plane mask of the pixels `window` holds."""
        held = numpy.zeros((height, width), dtype=numpy.bool)
        held[self.window(height, width)] = True
        return held


class Raster(msgspec.Struct, frozen=True, kw_only=True):
    """Pixel rows and columns splitting a positive-area global rectangle, rows top first."""

    bounds: Region
    shape: tuple[Count, Count]

    def __post_init__(self) -> None:
        """Refuses a rectangle with no width or height."""
        match self.bounds:
            case Region(left=left, right=right, bottom=bottom, top=top) if left == right or bottom == top:
                raise ValueError(self.bounds)

    @property
    def step(self) -> NDArray[numpy.float64]:
        """Pixel width and height."""
        return numpy.array(((self.bounds.right - self.bounds.left) / self.shape[1], (self.bounds.top - self.bounds.bottom) / self.shape[0]))

    @property
    def corners(self) -> NDArray[numpy.float64]:
        """Bottom-left corner of each pixel as `(rows, columns, 2)`."""
        step = self.step
        return numpy.stack(numpy.meshgrid(self.bounds.left + numpy.arange(self.shape[1]) * step[0], self.bounds.top - (numpy.arange(self.shape[0]) + 1) * step[1]), axis=-1)

    @property
    def centers(self) -> NDArray[numpy.float64]:
        """Center of each pixel as `(rows, columns, 2)`."""
        return self.corners + self.step / 2.0


class Quad(msgspec.Struct, frozen=True, kw_only=True):
    """Image quad corners clockwise from top left."""

    corners: tuple[tuple[Finite, Finite], tuple[Finite, Finite], tuple[Finite, Finite], tuple[Finite, Finite]] = ((0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0))

    @classmethod
    def of(cls, samples: NDArray[numpy.float64]) -> Self:
        """Reads corners from first two components of the first four samples."""
        first, second, third, fourth = ((float(row[0]), float(row[1])) for row in samples[:4])
        return cls(corners=(first, second, third, fourth))

    @classmethod
    def of_region(cls, region: Region) -> Self:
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


class Homography(Frozen, frozen=True, kw_only=True, eq=False):
    """Projective map from the unit plane onto a strictly convex quad, homogeneous scale one at the plane origin."""

    quad: Quad
    matrix: NDArray[numpy.float64]

    @classmethod
    def of(cls, quad: Quad) -> Outcome[Option[Self]]:
        """Returns exact 8x8 DLT projective map of `quad`, absent for a nonconvex quad, `OUTSIDE` fault when singular."""
        if not quad.convex:
            return Ok(NOTHING)
        try:
            solved = solve_projective_dlt(Quad().samples[:, :2], quad.samples[:, :2])
        except numpy.linalg.LinAlgError as error:
            return Error(Fault.of(Reason.OUTSIDE, cls, (quad.corners, error), member="corners of a projective quad"))
        if not numpy.isfinite(solved).all():
            return Error(Fault.of(Reason.OUTSIDE, cls, (quad.corners, solved), member="corners of a projective quad"))
        return Ok(Some(cls(quad=quad, matrix=solved)))

    def to_image(self, samples: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        """Maps plane samples to image, zero coverage beyond vanishing line."""
        return projected(self.matrix, samples)

    def to_plane(self, samples: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        """Maps image samples to plane, zero coverage beyond vanishing line."""
        return projected(numpy.asarray(numpy.linalg.inv(self.matrix), dtype=numpy.float64), samples)


class StMap(Frozen, frozen=True, kw_only=True, eq=False):
    """Source positions with coverage in blue and alpha, rows top first, sampled past each source edge by its OIIO wrap."""

    plane: NDArray[numpy.float32]
    extension: tuple[OpenImageIO.Wrap, OpenImageIO.Wrap]

    @classmethod
    def of(cls, mapped: NDArray[numpy.float64], extension: tuple[OpenImageIO.Wrap, OpenImageIO.Wrap], *, source_size: tuple[int, int]) -> Self:
        """Returns map of `(rows, columns, 3)` source positions with coverage, folding each axis at source texel centers."""

        def folded(position: NDArray[numpy.float64], size: int, mode: OpenImageIO.Wrap) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
            center = 0.5 / size
            match mode:
                case OpenImageIO.Wrap.Periodic:
                    return numpy.mod(position, 1.0), numpy.ones_like(position)
                case OpenImageIO.Wrap.Mirror:
                    return numpy.clip(1.0 - numpy.abs(numpy.mod(position, 2.0) - 1.0), center, 1.0 - center), numpy.ones_like(position)
                case OpenImageIO.Wrap.Clamp:
                    return numpy.clip(position, center, 1.0 - center), numpy.ones_like(position)
                case _:
                    return numpy.clip(position, center, 1.0 - center), numpy.clip(numpy.minimum(position, 1.0 - position) * size + 0.5, 0.0, 1.0)

        x, y = (folded(mapped[..., axis], size, mode) for axis, (size, mode) in enumerate(zip(source_size, extension)))
        coverage = mapped[..., 2] * x[1] * y[1]
        return cls(plane=numpy.ascontiguousarray(numpy.stack((x[0], y[0], coverage, coverage), axis=-1), dtype=numpy.float32), extension=extension)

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
        s, t = numpy.meshgrid((numpy.arange(width) + 0.5) / width, 1.0 - (numpy.arange(height) + 0.5) / height)
        return cls.of(mapping(numpy.stack((s, t, numpy.ones_like(s)), axis=-1)), extension, source_size=source_size)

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
        return joined(
            lambda warped, weights: checked(OpenImageIO.ImageBufAlgo.mul(warped, weights)),
            checked(OpenImageIO.ImageBufAlgo.st_warp(source, st, filtername, filterwidth, flip_t=True, roi=roi)),
            checked(OpenImageIO.ImageBufAlgo.channels(st, (2,) * channels)),
        ).bind(pixels)


# --- [OPERATIONS] -----------------------------------------------------------------------


def solve_projective_dlt(source: NDArray[numpy.float64], target: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Solves exact 3x3 projective homography `H` (`H[2, 2] == 1`) mapping four `(x, y)` `source` corners to `target` via 8x8 linear solve."""
    xs, ys = source[:, 0], source[:, 1]
    xd, yd = target[:, 0], target[:, 1]
    zeros = numpy.zeros(4, dtype=numpy.float64)
    ones = numpy.ones(4, dtype=numpy.float64)
    a = numpy.empty((8, 8), dtype=numpy.float64)
    a[0::2] = numpy.column_stack((xs, ys, ones, zeros, zeros, zeros, -xd * xs, -xd * ys))
    a[1::2] = numpy.column_stack((zeros, zeros, zeros, xs, ys, ones, -yd * xs, -yd * ys))
    b = numpy.empty(8, dtype=numpy.float64)
    b[0::2] = xd
    b[1::2] = yd
    solution = numpy.linalg.solve(a, b)
    return numpy.append(solution, 1.0).reshape(3, 3)


@numpy.errstate(over="ignore")
def projected(matrix: NDArray[numpy.float64], samples: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Projects homogeneous `(..., 3)` samples through `matrix`, dropping points beyond the vanishing line."""
    finite = numpy.isfinite(samples[..., :2]).all(axis=-1, keepdims=True)
    homogeneous = numpy.where(finite, samples[..., :2], 0.0) @ matrix[:, :2].T + matrix[:, 2]
    near = finite & (homogeneous[..., 2:] > 0.0)
    planar = numpy.divide(homogeneous[..., :2], homogeneous[..., 2:], out=numpy.zeros_like(homogeneous[..., :2]), where=near)
    covered = near & numpy.isfinite(planar).all(axis=-1, keepdims=True)
    return numpy.concatenate((numpy.where(covered, planar, 0.0), numpy.where(covered, samples[..., 2:], 0.0)), axis=-1)


def softened(plane: NDArray[numpy.float64], raster: Raster, radius: float) -> NDArray[numpy.float64]:
    """Returns `plane` over `raster` blurred by a Gaussian of `radius` global units, edges extended."""
    return gaussian_filter(plane, radius / raster.step[::-1], axes=(0, 1), mode="nearest")


def slope(plane: NDArray[numpy.float64], raster: Raster) -> NDArray[numpy.float64]:
    """Returns the Sobel gradient of a scalar `plane` over `raster` per global unit, rightward and upward, as `(rows, columns, 2)`."""
    return numpy.stack((sobel(plane, axis=1, mode="nearest") / (8.0 * raster.step[0]), -sobel(plane, axis=0, mode="nearest") / (8.0 * raster.step[1])), axis=-1)


def tapped(plane: NDArray[numpy.float64], raster: Raster, points: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Returns bilinear samples of a scalar `plane` over `raster` at global `(..., 2)` points, edges extended."""
    step = raster.step
    return map_coordinates(plane, numpy.stack(((raster.bounds.top - points[..., 1]) / step[1] - 0.5, (points[..., 0] - raster.bounds.left) / step[0] - 0.5)), order=1, mode="nearest", prefilter=False)


def displaced(
    plane: NDArray[numpy.float32],
    raster: Raster,
    positions: NDArray[numpy.float64],
    coverage: NDArray[numpy.float64],
    extension: tuple[OpenImageIO.Wrap, OpenImageIO.Wrap],
    *,
    filtername: str = "triangle",
    filterwidth: float = 2.0,
) -> Outcome[NDArray[numpy.float32]]:
    """Returns `plane` over `raster` sampled at each pixel's global source position through `extension`, weighted by `coverage`."""
    bounds = raster.bounds
    height, width = raster.shape
    mapped = numpy.stack(((positions[..., 0] - bounds.left) / (bounds.right - bounds.left), (positions[..., 1] - bounds.bottom) / (bounds.top - bounds.bottom), coverage), axis=-1)
    return StMap.of(mapped, extension, source_size=(width, height)).warp(plane, filtername=filtername, filterwidth=filterwidth)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Homography", "Quad", "Raster", "Region", "StMap", "displaced", "slope", "softened", "tapped"]
