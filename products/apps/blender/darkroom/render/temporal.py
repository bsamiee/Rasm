"""Motion-compensated reconstruction of the current frame's native Combined pass."""

from typing import Annotated, Final, Literal

import bpy
from colour import RGB_to_HSV
import numpy as np
from scipy.ndimage import map_coordinates

from rasm.extension.render import FollowUp, FollowUpSettings, Pixels, TemporalPlane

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
    return np.divide(rgb, alpha, out=np.zeros_like(rgb), where=alpha > 0)


def _reconstructed(settings: TemporalDenoise, center: TemporalPlane, previous: TemporalPlane | None, following: TemporalPlane | None) -> Pixels:
    """Warp neighboring pixels using Blender's native XYZW vectors and preserve current alpha."""
    color, motion = center
    current = _straight(color)
    hue, saturation, value = np.moveaxis(RGB_to_HSV(current), -1, 0)
    height, width = color.shape[:2]
    row, column = np.ogrid[:height, :width]
    thresholds = np.asarray((settings.hue, settings.saturation, settings.value), dtype=np.float32)

    def contribution(neighbor: TemporalPlane, toward: int, reverse: int, direction: float) -> Pixels:
        image, velocity = neighbor
        vectors = motion[..., toward : toward + 2]
        dx, dy = np.moveaxis(vectors, -1, 0)
        y, x = row - direction * dy, column + direction * dx
        inside = (y >= 0) & (y <= height - 1) & (x >= 0) & (x <= width - 1)
        coordinates = np.stack((np.where(inside, y, 0), np.where(inside, x, 0)))

        def sample(plane: Pixels, order: Literal[0, 1]) -> Pixels:
            return np.stack(tuple(map_coordinates(channel, coordinates, order=order, prefilter=False) for channel in np.moveaxis(plane, -1, 0)), axis=-1)

        warped = sample(image, 1)
        returned = sample(velocity[..., reverse : reverse + 2], 0)
        agreed = inside & (warped[..., 3] > 0) & np.all(np.abs(returned - vectors) <= settings.tolerance, axis=-1)
        rgb = _straight(warped)
        other_hue, other_sat, other_value = np.moveaxis(RGB_to_HSV(rgb), -1, 0)
        spread = np.abs(hue - other_hue)
        distances = np.stack((np.minimum(spread, 1.0 - spread), np.abs(saturation * value - other_sat * other_value), np.abs(value - other_value)), axis=-1)
        similarity = np.divide(thresholds - distances, thresholds, out=np.zeros_like(distances), where=thresholds > 0)
        weight = np.where(agreed, np.clip(similarity, 0, 1).prod(axis=-1) * settings.max_weight, 0).astype(np.float32)
        return weight[..., None] * (rgb - current)

    alpha = color[..., 3:]
    result = color.copy()
    for neighbor, toward, reverse, direction in ((previous, 0, 2, 1.0), (following, 2, 0, -1.0)):
        if neighbor is not None:
            result[..., :3] += alpha * contribution(neighbor, toward, reverse, direction)
    return result


# --- [COMPOSITION] ----------------------------------------------------------------------

temporal_denoise: Final = FollowUp(key="temporal_denoise", form=TemporalDenoise, blended=_reconstructed)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["temporal_denoise"]
