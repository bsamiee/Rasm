"""Iris outlines and coverage kernels, radial lens distortion, lateral color fringes, and thin-lens defocus, written once over any namespace."""

import itertools
import math
from typing import Annotated

from expression import Option, Some
import msgspec
import numpy
from numpy.polynomial import Polynomial
from numpy.typing import NDArray
from scipy.integrate import quad_vec

from rasm.records.fields import Positive, Unit

from .arithmetic import Elementwise, Namespace, smoothstep
from .panoramas import ImagePoint, shares
from .units import Bearing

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
        across = self.across(angles, ns)
        straight, curved = (1.0 - self.roundness) * scale, self.roundness * scale
        denominator = 1.0 - straight * straight * (across * across)
        return (ns.sqrt(curved * curved * (across * across) + denominator * math.cos(self.sector / 2.0) ** 2) * straight + curved) / denominator

    def band[V: Elementwise, B](self, angles: V, ns: Namespace[V, B]) -> tuple[V, V]:
        """Returns outer radius and annular thickness without subtracting close roots."""
        across = self.across(angles, ns)
        outer, inner = self.radial(angles, ns), self.radial(angles, ns, self.obstruction)
        half = math.cos(self.sector / 2.0)
        width = outer / (
            1.0
            - across
            * across
            * (outer + inner)
            * (self.obstruction * (1.0 - self.roundness))
            / (ns.sqrt(outer * outer * (across * across) + half * half) + ns.sqrt(inner * inner * (across * across) + half * half))
        )
        return outer, width * (1.0 - self.obstruction)

    def profile[V: Elementwise, B](self, x: V, y: V, softness: float, ns: Namespace[V, B]) -> V:
        """Returns the continuous inward cubic rim over iris and obstruction at offsets in circumradii, hard edged at zero softness."""
        outer, thickness = self.band(ns.atan2(y, x), ns)
        gap = outer - ns.hypot(x, y)
        match softness:
            case 0.0:
                inside = ns.where(ns.less(gap, thickness), 1.0, 0.0) if self.obstruction > 0.0 else 1.0
                return ns.where(ns.greater(gap, 0.0), inside, 0.0)
            case _:
                outside = smoothstep(ns.minimum(ns.maximum(gap / softness, 0.0), 1.0))
                return outside * smoothstep(ns.minimum(ns.maximum((thickness - gap) / softness, 0.0), 1.0)) if self.obstruction > 0.0 else outside

    def integral(self, softness: float, *, epsabs: float, epsrel: float) -> tuple[float, float]:
        """Estimates unit-profile area with exact piecewise-polynomial radial integrals."""

        def radial_area(angle: float) -> NDArray[numpy.float64]:
            outside_radius, band = self.band(numpy.array((angle,)), numpy)
            outer, thickness = float(outside_radius[0]), float(band[0])
            match softness, thickness:
                case 0.0, _:
                    return numpy.array((thickness * (outer - thickness / 2.0),))
                case _, 0.0:
                    return numpy.zeros(1, dtype=numpy.float64)
                case _:
                    pass
            cuts = sorted({0.0, 1.0, min(1.0, softness / thickness), max(0.0, 1.0 - softness / thickness)})

            def piece(first: float, last: float) -> float:
                span = last - first
                gap = thickness * Polynomial((first, span))
                outside = gap / softness if thickness * (first + last) / 2.0 < softness else Polynomial((1.0,))
                inside = (thickness - gap) / softness if self.obstruction > 0.0 and thickness * (1.0 - (first + last) / 2.0) < softness else Polynomial((1.0,))
                primitive = ((outer - gap) * smoothstep(outside) * smoothstep(inside)).integ()
                return thickness * span * float(primitive(1.0) - primitive(0.0))

            return numpy.array((sum(itertools.starmap(piece, itertools.pairwise(cuts))),))

        area, error = quad_vec(radial_area, 0.0, math.tau, epsabs=epsabs, epsrel=epsrel, points=math.pi / 2.0 - self.rotation + self.sector * numpy.arange(self.blades))
        return float(area[0]), error

    def coverage(self, xedges: NDArray[numpy.float64], yedges: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        """Estimates pupil area fractions for Cartesian cells in circumradii."""
        match self.obstruction:
            case 1.0:
                return numpy.zeros((max(0, len(yedges) - 1), max(0, len(xedges) - 1)), dtype=numpy.float64)
            case _:
                pass
        sector = self.sector
        x = numpy.stack((xedges[:-1], xedges[1:]))
        y = numpy.stack((yedges[:-1], yedges[1:]))
        half_edge = math.cos(sector / 2.0)
        polygon = 1.0 - self.roundness
        xc = x.mean(axis=0)[None, :]
        yc = y.mean(axis=0)[:, None]
        radius = numpy.hypot(xc, yc)
        local = numpy.remainder(numpy.arctan2(yc, xc) + self.rotation - math.pi / 2.0, sector) - sector / 2.0
        bound = polygon * numpy.hypot(half_edge, radius * numpy.sin(local)) + self.roundness
        outer_distance = radius - bound
        inner_distance = radius - self.obstruction * bound
        half_diagonal = numpy.hypot(numpy.diff(xedges)[None, :], numpy.diff(yedges)[:, None]) / 2.0
        rows, columns = numpy.nonzero((numpy.abs(outer_distance) <= (1.0 + polygon) * half_diagonal) | (numpy.abs(inner_distance) <= (1.0 + self.obstruction * polygon) * half_diagonal))
        result = numpy.asarray((outer_distance < 0.0) & (inner_distance > 0.0), dtype=numpy.float64)
        match len(rows):
            case 0:
                return result
            case _:
                pass
        xmin = x.min(axis=0)[columns]
        xmax = x.max(axis=0)[columns]
        ymin = y.min(axis=0)[rows]
        ymax = y.max(axis=0)[rows]
        cell_area = (xmax - xmin) * (ymax - ymin)
        if self.roundness == 1.0:

            def disc(radius: float) -> NDArray[numpy.float64]:
                def integral(edge: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
                    length = numpy.minimum(numpy.abs(edge), radius)
                    height = numpy.sqrt(radius**2 - length**2)
                    return numpy.asarray((length * height + radius**2 * numpy.arctan2(length, height)) / 2.0)

                def quadrant(x: NDArray[numpy.float64], y: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
                    segment = integral(x) + integral(y) - math.pi * radius**2 / 4.0
                    return numpy.where(x**2 + y**2 <= radius**2, x * y, numpy.sign(x * y) * segment)

                return quadrant(xmax, ymax) - quadrant(xmin, ymax) - quadrant(xmax, ymin) + quadrant(xmin, ymin)

            result[rows, columns] = numpy.clip((disc(1.0) - disc(self.obstruction)) / cell_area, 0.0, 1.0)
            return result

        center = numpy.arctan2(yc[rows, 0], xc[0, columns])
        corners = numpy.arctan2(numpy.stack((ymin, ymin, ymax, ymax), axis=1), numpy.stack((xmin, xmax, xmin, xmax), axis=1))
        offsets = (corners - center[:, None] + math.pi) % math.tau - math.pi
        enclosing_origin = (xmin <= 0.0) & (xmax >= 0.0) & (ymin <= 0.0) & (ymax >= 0.0)
        start = numpy.where(enclosing_origin, -math.pi, offsets.min(axis=1))
        stop = numpy.where(enclosing_origin, math.pi, offsets.max(axis=1))
        divisions = numpy.concatenate((math.pi / 2.0 - self.rotation + sector * numpy.arange(self.blades), math.pi / 2.0 * numpy.arange(4)))
        divisions = (divisions[None, :] - center[:, None] + math.pi) % math.tau - math.pi
        cuts: NDArray[numpy.float64] = numpy.sort(numpy.clip(numpy.concatenate((offsets, divisions, start[:, None], stop[:, None]), axis=1), start[:, None], stop[:, None]), axis=1)
        owners, intervals = numpy.nonzero(numpy.diff(cuts, axis=1) > 0.0)
        first = center[owners] + cuts[owners, intervals]
        span = cuts[owners, intervals + 1] - cuts[owners, intervals]
        limits = numpy.stack((numpy.stack((xmin[owners], ymin[owners])), numpy.stack((xmax[owners], ymax[owners]))))
        parallel_inside = (limits[0] <= 0.0) & (limits[1] >= 0.0)

        def area(position: float) -> NDArray[numpy.float64]:
            angle = first + span * position
            band: tuple[NDArray[numpy.float64], NDArray[numpy.float64]] = self.band(angle, numpy)
            outer, thickness = band
            width = thickness / (1.0 - self.obstruction)
            direction = numpy.stack((numpy.cos(angle), numpy.sin(angle)))
            transverse = direction != 0.0
            entering = numpy.full(direction.shape, numpy.inf, dtype=numpy.float64)
            entering[parallel_inside] = -numpy.inf
            leaving = -entering
            numpy.divide(numpy.where(direction >= 0.0, limits[0], limits[1]), direction, out=entering, where=transverse)
            numpy.divide(numpy.where(direction >= 0.0, limits[1], limits[0]), direction, out=leaving, where=transverse)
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
        return Some(radius).filter(lambda _: self.obstruction < 1.0).map(self._plane)

    def psf_kernel(self, radius: float, /, *, chromatic_shift: float = 0.0) -> Option[NDArray[numpy.float32]]:
        """Returns an odd-sided RGB point spread kernel with unit channel energy, absent for a closed iris."""

        def channels(iris: Aperture) -> NDArray[numpy.float32]:
            radii = tuple(max(0.0, radius * float(factor)) for factor in fringed(numpy.array(chromatic_shift, dtype=numpy.float64), numpy))
            half = math.ceil(max(radii))
            planes = {r: numpy.pad(iris._plane(r), half - math.ceil(r)) for r in dict.fromkeys(radii)}
            return numpy.stack(tuple(map(planes.__getitem__, radii)), axis=-1, dtype=numpy.float32)

        return Some(self).filter(lambda iris: iris.obstruction < 1.0).map(channels)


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
