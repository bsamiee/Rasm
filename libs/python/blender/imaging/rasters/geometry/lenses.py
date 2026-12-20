"""Iris outlines and coverage kernels, radial lens distortion, lateral color fringes, and thin-lens defocus, written once over any namespace."""

import math
from typing import Annotated

from expression import NOTHING, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.integrate import quad_vec
from scipy.special import roots_sh_legendre

from rasm.rasters.geometry.arithmetic import Elementwise, Namespace, smoothstep
from rasm.rasters.geometry.panoramas import ImagePoint, shares
from rasm.rasters.geometry.units import Bearing
from rasm.records.fields import Positive, Unit

# --- [MODELS] ---------------------------------------------------------------------------


class Aperture(msgspec.Struct, frozen=True, kw_only=True):
    """Iris outline of bokeh and diffraction pupils."""

    blades: Annotated[int, msgspec.Meta(ge=3, le=24)] = 5
    rotation: Bearing = 0.0
    roundness: Unit = 1.0
    obstruction: Unit = 0.0

    @property
    def sector(self) -> float:
        """Angle one blade spans."""
        return math.tau / self.blades

    def across[V: Elementwise, B](self, angles: V, ns: Namespace[V, B]) -> V:
        """Returns the sine of each polar angle's offset from its blade's middle."""
        return ns.sin((angles + (self.rotation - math.pi / 2.0)) % self.sector - self.sector / 2.0)

    def radial[V: Elementwise, B](self, angles: V, ns: Namespace[V, B], scale: float = 1.0) -> V:
        """Returns positive iris boundary radius per polar angle, the outline at circumradius `scale`."""
        return self._radial(self.across(angles, ns), ns, scale)

    def _radial[V: Elementwise, B](self, across: V, ns: Namespace[V, B], scale: float) -> V:
        straight, curved = (1.0 - self.roundness) * scale, self.roundness * scale
        sine_squared = across * across
        denominator = 1.0 - sine_squared * (straight * straight)
        return (ns.sqrt(sine_squared * (curved * curved) + denominator * math.cos(self.sector / 2.0) ** 2) * straight + curved) / denominator

    def band[V: Elementwise, B](self, angles: V, ns: Namespace[V, B]) -> tuple[V, V]:
        """Returns outer radius and annular thickness without subtracting close roots."""
        return self._band(self.across(angles, ns), ns)

    def _band[V: Elementwise, B](self, across: V, ns: Namespace[V, B]) -> tuple[V, V]:
        outer, inner = self._radial(across, ns, 1.0), self._radial(across, ns, self.obstruction)
        sine_squared, cosine_squared = across * across, math.cos(self.sector / 2.0) ** 2
        lengths = ns.sqrt(outer * outer * sine_squared + cosine_squared) + ns.sqrt(inner * inner * sine_squared + cosine_squared)
        width = outer / (1.0 - sine_squared * (outer + inner) * (self.obstruction * (1.0 - self.roundness)) / lengths)
        return outer, width * (1.0 - self.obstruction)

    def profile[V: Elementwise, B](self, x: V, y: V, softness: float, ns: Namespace[V, B]) -> V:
        """Returns the continuous inward cubic rim over iris and obstruction at offsets in circumradii, hard edged at zero softness."""
        outer, thickness = self.band(ns.atan2(y, x), ns)
        return self._rim(outer - ns.hypot(x, y), thickness, softness, ns)

    def _rim[V: Elementwise, B](self, gap: V, thickness: V, softness: float, ns: Namespace[V, B]) -> V:
        if softness == 0.0:
            inside = ns.logical_and(ns.greater(gap, 0.0), ns.less(gap, thickness)) if self.obstruction > 0.0 else ns.greater(gap, 0.0)
            return ns.where(inside, 1.0, 0.0)
        outside = smoothstep(ns.minimum(ns.maximum(gap / softness, 0.0), 1.0))
        return outside * smoothstep(ns.minimum(ns.maximum((thickness - gap) / softness, 0.0), 1.0)) if self.obstruction > 0.0 else outside

    def integral(self, softness: float, *, epsabs: float, epsrel: float) -> tuple[float, float]:
        """Estimates unit-profile area with exact piecewise-polynomial radial integrals."""
        positions, weights = roots_sh_legendre(4)

        def radial_area(offset: float) -> float:
            outer, thickness = self._band(numpy.asarray(math.sin(offset)), numpy)
            if softness == 0.0:
                return float(thickness * (outer - thickness / 2.0))
            width = float(thickness)
            cuts = numpy.sort(numpy.clip((0.0, softness, width - softness, width), 0.0, width))
            spans = numpy.diff(cuts)[:, None]
            gaps = cuts[:-1, None] + spans * positions
            return numpy.sum((outer - gaps) * self._rim(gaps, thickness, softness, numpy) * spans * weights, dtype=numpy.float64).item()

        sectors = 2 * self.blades
        area, error = quad_vec(radial_area, 0.0, self.sector / 2.0, epsabs=epsabs / sectors, epsrel=epsrel)
        return area * sectors, error * sectors

    def coverage(self, xedges: NDArray[numpy.float64], yedges: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        """Estimates pupil area fractions for Cartesian cells in circumradii."""
        if self.obstruction == 1.0:
            return numpy.zeros((max(0, len(yedges) - 1), max(0, len(xedges) - 1)), dtype=numpy.float64)
        sector = self.sector
        x = numpy.stack((xedges[:-1], xedges[1:]))
        y = numpy.stack((yedges[:-1], yedges[1:]))
        half_edge = math.cos(sector / 2.0)
        polygon = 1.0 - self.roundness
        xc = x.mean(axis=0)[None, :]
        yc = y.mean(axis=0)[:, None]
        radius = numpy.hypot(xc, yc)
        bound = polygon * numpy.hypot(half_edge, radius * self.across(numpy.atan2(yc, xc), numpy)) + self.roundness
        outer_distance = radius - bound
        inner_distance = radius - self.obstruction * bound
        half_diagonal = numpy.hypot(numpy.diff(xedges)[None, :], numpy.diff(yedges)[:, None]) / 2.0
        rows, columns = numpy.nonzero((numpy.abs(outer_distance) <= (1.0 + polygon) * half_diagonal) | (numpy.abs(inner_distance) <= (1.0 + self.obstruction * polygon) * half_diagonal))
        result = numpy.asarray((outer_distance < 0.0) & (inner_distance > 0.0), dtype=numpy.float64)
        if not rows.size:
            return result
        xmin = x.min(axis=0)[columns]
        xmax = x.max(axis=0)[columns]
        ymin = y.min(axis=0)[rows]
        ymax = y.max(axis=0)[rows]
        cell_area = (xmax - xmin) * (ymax - ymin)
        corners = numpy.stack(numpy.broadcast_arrays(numpy.stack((xmin, xmax))[:, None], numpy.stack((ymin, ymax))[None, :]))
        if self.roundness == 1.0:
            points = numpy.moveaxis(corners, 0, -1)
            distance_squared = numpy.vecdot(points, points)
            rectangle = points.prod(axis=-1)

            def disc(radius: float) -> NDArray[numpy.float64]:
                squared = radius**2
                length = numpy.minimum(numpy.abs(points), radius)
                height = numpy.sqrt(squared - length**2)
                segment = (length * height + squared * numpy.atan2(length, height)).sum(axis=-1) / 2.0 - math.pi * squared / 4.0
                quadrant = numpy.where(distance_squared <= squared, rectangle, numpy.sign(rectangle) * segment)
                return numpy.diff(numpy.diff(quadrant, axis=0), axis=1).ravel()

            result[rows, columns] = numpy.clip((disc(1.0) - disc(self.obstruction)) / cell_area, 0.0, 1.0)
            return result

        center = numpy.arctan2(yc[rows, 0], xc[0, columns])
        angles = numpy.atan2(corners[1], corners[0]).reshape(4, -1).T
        offsets = (angles - center[:, None] + math.pi) % math.tau - math.pi
        enclosing_origin = (xmin <= 0.0) & (xmax >= 0.0) & (ymin <= 0.0) & (ymax >= 0.0)
        start = numpy.where(enclosing_origin, -math.pi, offsets.min(axis=1))
        stop = numpy.where(enclosing_origin, math.pi, offsets.max(axis=1))
        divisions = numpy.concatenate((math.pi / 2.0 - self.rotation + sector * numpy.arange(self.blades), math.pi / 2.0 * numpy.arange(4)))
        divisions = (divisions[None, :] - center[:, None] + math.pi) % math.tau - math.pi
        cuts: NDArray[numpy.float64] = numpy.sort(numpy.clip(numpy.concatenate((offsets, divisions, start[:, None], stop[:, None]), axis=1), start[:, None], stop[:, None]), axis=1)
        owners, intervals = numpy.nonzero(numpy.diff(cuts, axis=1) > 0.0)
        first = center[owners] + cuts[owners, intervals]
        span = cuts[owners, intervals + 1] - cuts[owners, intervals]
        limits = numpy.stack((corners[:, 0, 0, owners], corners[:, 1, 1, owners]))
        parallel = numpy.where((limits[0] <= 0.0) & (limits[1] >= 0.0), -numpy.inf, numpy.inf)

        def area(position: float) -> NDArray[numpy.float64]:
            angle = first + span * position
            outer, thickness = self.band(angle, numpy)
            width = thickness / (1.0 - self.obstruction)
            direction = numpy.stack((numpy.cos(angle), numpy.sin(angle)))
            entering, leaving = numpy.divide(numpy.where(direction >= 0.0, limits, limits[::-1]), direction, out=numpy.stack((parallel, -parallel)), where=direction != 0.0)
            lower = entering.max(axis=0)
            upper = leaving.min(axis=0)
            near = numpy.clip((outer - upper) / thickness, 0.0, 1.0)
            far = numpy.clip((outer - lower) / thickness, 0.0, 1.0)
            return numpy.asarray(span * width * numpy.clip(far - near, 0.0, None) * (outer - thickness * (far + near) / 2.0), dtype=numpy.float64)

        integrated, _ = quad_vec(area, 0.0, 1.0)
        result[rows, columns] = numpy.bincount(owners, weights=integrated, minlength=len(rows)) * (1.0 - self.obstruction) / cell_area
        return result

    def _plane(self, radius: float) -> NDArray[numpy.float64]:
        half = math.ceil(radius)
        edges = (numpy.arange(2 * half + 2, dtype=numpy.float64) - half - 0.5) / (radius or 1.0)
        covered = self.coverage(edges, -edges) if radius > 0.0 else numpy.ones((1, 1), dtype=numpy.float64)
        return covered / float(covered.sum())

    def kernel(self, radius: float, /) -> Option[NDArray[numpy.float64]]:
        """Returns the normalized coverage kernel at the given pixel radius, a single tap at zero and absent for a closed iris."""
        return Some(self._plane(radius)) if self.obstruction < 1.0 else NOTHING

    def psf_kernel(self, radius: float, /, *, chromatic_shift: float = 0.0) -> Option[NDArray[numpy.float32]]:
        """Returns an odd-sided RGB point spread kernel with unit channel energy, absent for a closed iris."""
        if self.obstruction < 1.0:
            radii = tuple(max(0.0, radius * float(factor)) for factor in fringed(numpy.array(chromatic_shift, dtype=numpy.float64), numpy))
            half = math.ceil(max(radii))
            planes = {r: numpy.pad(self._plane(r), half - math.ceil(r)) for r in dict.fromkeys(radii)}
            return Some(numpy.stack(tuple(map(planes.__getitem__, radii)), axis=-1, dtype=numpy.float32))
        return NOTHING


class Radial[V: Elementwise](msgspec.Struct, frozen=True, kw_only=True):
    """Circular radial distortion, barrel above 0 and pincushion below, and zoom normalized by the displayed greater side, the distortion an elementwise value of the namespace its maps run in and the zoom one or a float."""

    distortion: V
    scale: V | float
    aspect: Positive

    @classmethod
    def fitted[B](cls, distortion: V, fit: V | float, smaller: V | float, ns: Namespace[V, B], *, aspect: Positive) -> "Radial[V]":
        """Returns distortion keeping the frame edge fixed, or a barrel's corner through `fit`, `smaller` the shorter frame side over the greater."""
        return cls(distortion=distortion, scale=1.0 / (distortion * (ns.where(ns.greater(distortion, 0.0), fit * smaller * smaller, 0.0) + 1.0) + 1.0), aspect=aspect)

    def to_rectilinear[B](self, point: ImagePoint[V], ns: Namespace[V, B]) -> ImagePoint[V]:
        """Maps lens positions to rectilinear samples, covering the real branch alone."""
        s, t, coverage = point
        across, up, (width, height) = s - 0.5, t - 0.5, shares(self.aspect)
        strength = ns.sqrt(ns.abs(self.distortion)) * self.scale * 4.0
        radius = ns.hypot(across * strength * width, up * strength * height)
        pincushion = ns.less(self.distortion, 0.0)
        covered = ns.logical_or(pincushion, ns.less_equal(radius, 1.0))
        root = ns.where(pincushion, radius * radius + 1.0, ns.maximum((1.0 - radius) * (radius + 1.0), 0.0))
        shrink = ns.where(covered, self.scale * 2.0 / (ns.sqrt(root) + 1.0), 0.0)
        return across * shrink + 0.5, up * shrink + 0.5, ns.where(covered, coverage, 0.0)

    def to_lens[B](self, point: ImagePoint[V], ns: Namespace[V, B]) -> ImagePoint[V]:
        """Maps rectilinear positions to lens samples on the forward map's inverse branch."""
        s, t, coverage = point
        across, up, (width, height) = s - 0.5, t - 0.5, shares(self.aspect)
        strength = ns.sqrt(ns.abs(self.distortion)) * 2.0
        radius = ns.hypot(across * strength * width, up * strength * height)
        barrel = ns.greater_equal(self.distortion, 0.0)
        covered = ns.logical_or(ns.less(radius, 1.0), ns.logical_and(barrel, ns.less_equal(radius, 1.0)))
        grow = ns.where(covered, 1.0 / ns.where(covered, (radius * radius * ns.where(barrel, 1.0, -1.0) + 1.0) * self.scale, 1.0), 0.0)
        return across * grow + 0.5, up * grow + 0.5, ns.where(covered, coverage, 0.0)


class Optics(msgspec.Struct, frozen=True, kw_only=True):
    """Lens focal length in meters and f-number."""

    focal_length: Positive
    f_number: Positive


class ThinLens(Optics, frozen=True, kw_only=True):
    """Thin lens focus distance and sensor width in meters."""

    focus: Positive
    sensor: Positive

    def confusion[V: Elementwise, B](self, depth: V, ns: Namespace[V, B]) -> V:
        """Returns circle of confusion radius over sensor width at scene depths, unbounded when focused at the focal length."""
        gap = abs(self.focus - self.focal_length)
        return ns.abs(self.focus / depth - 1.0) * (self.focal_length**2 / (2.0 * self.f_number * self.sensor * gap) if gap else math.inf)


# --- [OPERATIONS] -----------------------------------------------------------------------


def fringed[V: Elementwise, B](shift: V, ns: Namespace[V, B]) -> tuple[V, V, V]:
    """Returns the red, green, and blue radius factors of a lateral color fringe, `shift` from -1 to 1 moving it toward blue above zero."""
    return 1.0 - ns.maximum(shift, 0.0), 1.0 - ns.abs(shift) * 0.5, ns.minimum(shift, 0.0) + 1.0


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Aperture", "Optics", "Radial", "ThinLens", "fringed"]
