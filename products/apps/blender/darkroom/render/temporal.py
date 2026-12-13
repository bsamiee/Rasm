"""Motion-compensated reconstruction of the current frame's native Combined pass."""

from typing import Annotated, Final, Literal

import bpy
from colour import RGB_to_HSV
import numpy
from scipy.ndimage import map_coordinates

from rasm.blender.render import FollowUp, FollowUpSettings, Pixels, TemporalPlane

# --- [MODELS] ---------------------------------------------------------------------------


class TemporalDenoise(FollowUpSettings):
    """Thresholds and blend strength for temporal reconstruction."""

    hue: Annotated[float, bpy.props.FloatProperty(name="Hue Threshold", description="Hue distance zeroing neighbor weight", min=0.0, default=0.1)]
    saturation: Annotated[float, bpy.props.FloatProperty(name="Saturation Threshold", description="Chroma distance zeroing neighbor weight", min=0.0, default=0.05)]
    value: Annotated[float, bpy.props.FloatProperty(name="Value Threshold", description="Value distance zeroing neighbor weight", min=0.0, default=0.05)]
    max_weight: Annotated[float, bpy.props.FloatProperty(name="Max Weight", description="Largest share per neighbor frame", min=0.0, max=1 / 3, default=0.3)]
    tolerance: Annotated[float, bpy.props.FloatProperty(name="Motion Tolerance", description="Allowed reverse-motion error in pixels", min=0.0, default=1.0)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _straight(rgba: Pixels) -> Pixels:
    """Unassociates transparent color for comparison and blending."""
    alpha = rgba[..., 3:]
    rgb = rgba[..., :3]
    return numpy.divide(rgb, alpha, out=numpy.zeros_like(rgb), where=alpha > 0)


def _reconstructed(settings: TemporalDenoise, center: TemporalPlane, previous: TemporalPlane | None, following: TemporalPlane | None) -> Pixels:
    """Warp neighboring pixels using Blender's native XYZW vectors and preserve current alpha."""
    color, motion = center
    current = _straight(color)
    hue, saturation, value = numpy.moveaxis(RGB_to_HSV(current), -1, 0)
    height, width = color.shape[:2]
    row, column = numpy.ogrid[:height, :width]
    thresholds = numpy.asarray((settings.hue, settings.saturation, settings.value), dtype=numpy.float32)

    def contribution(neighbor: TemporalPlane, toward: int, reverse: int, direction: float) -> Pixels:
        image, velocity = neighbor
        vectors = motion[..., toward : toward + 2]
        dx, dy = numpy.moveaxis(vectors, -1, 0)
        y, x = row - direction * dy, column + direction * dx
        inside = (y >= 0) & (y <= height - 1) & (x >= 0) & (x <= width - 1)
        coordinates = numpy.stack((numpy.where(inside, y, 0), numpy.where(inside, x, 0)))

        def sample(plane: Pixels, order: Literal[0, 1]) -> Pixels:
            return numpy.stack(tuple(map_coordinates(channel, coordinates, order=order, prefilter=False) for channel in numpy.moveaxis(plane, -1, 0)), axis=-1)

        warped = sample(image, 1)
        returned = sample(velocity[..., reverse : reverse + 2], 0)
        agreed = inside & (warped[..., 3] > 0) & numpy.all(numpy.abs(returned - vectors) <= settings.tolerance, axis=-1)
        rgb = _straight(warped)
        other_hue, other_sat, other_value = numpy.moveaxis(RGB_to_HSV(rgb), -1, 0)
        spread = numpy.abs(hue - other_hue)
        distances = numpy.stack((numpy.minimum(spread, 1.0 - spread), numpy.abs(saturation * value - other_sat * other_value), numpy.abs(value - other_value)), axis=-1)
        similarity = numpy.divide(thresholds - distances, thresholds, out=numpy.zeros_like(distances), where=thresholds > 0)
        weight = numpy.where(agreed, numpy.clip(similarity, 0, 1).prod(axis=-1) * settings.max_weight, 0).astype(numpy.float32)
        return weight[..., None] * (rgb - current)

    alpha = color[..., 3:]
    changes = (alpha * contribution(neighbor, toward, reverse, direction) for neighbor, toward, reverse, direction in ((previous, 0, 2, 1.0), (following, 2, 0, -1.0)) if neighbor is not None)
    return numpy.concatenate((sum(changes, start=color[..., :3]), alpha), axis=-1)


# --- [COMPOSITION] ----------------------------------------------------------------------

temporal_denoise: Final = FollowUp(key="temporal_denoise", form=TemporalDenoise, blended=_reconstructed)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["temporal_denoise"]
