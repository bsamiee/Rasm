"""Lens distortion, lateral color fringes and thin-lens defocus."""

import math

import msgspec

from rasm.rasters.geometry.arithmetic import Elementwise, Namespace
from rasm.rasters.geometry.panoramas import ImagePoint, shares
from rasm.records.fields import Positive

# --- [TYPES] ----------------------------------------------------------------------------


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

__all__ = ["Optics", "Radial", "ThinLens", "fringed"]
