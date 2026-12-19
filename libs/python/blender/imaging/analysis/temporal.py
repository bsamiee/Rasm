"""Motion-compensated multi-frame temporal denoiser using pure float32 NumPy HSV, OpenImageIO `st_warp`, and straight-alpha unassociation."""

from itertools import starmap
from typing import Annotated

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.records.faults import accumulated, Fault, Outcome
from rasm.records.fields import NonNegative

from ..errors import ImagingReason
from ..files.buffers import checked, Frozen, pixels, unassociated

# --- [MODELS] ---------------------------------------------------------------------------


class TemporalDenoise(msgspec.Struct, frozen=True, kw_only=True):
    """Perceptual HSV rejection thresholds, neighbor blend ceiling, and bidirectional flow tolerance."""

    hue: NonNegative = 0.1
    saturation: NonNegative = 0.05
    value: NonNegative = 0.05
    max_weight: Annotated[float, msgspec.Meta(ge=0.0, le=1.0 / 3.0)] = 0.3
    tolerance: NonNegative = 1.0


class TemporalFrame(Frozen, frozen=True, kw_only=True, eq=False):
    """Associated RGBA frame `(H, W, 4)` paired with Blender XYZW motion vectors `(H, W, 4)`."""

    color: NDArray[numpy.float32]
    motion: NDArray[numpy.float32]


# --- [OPERATIONS] -----------------------------------------------------------------------


def rgb_to_hsv(rgb: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
    """Converts `(..., 3)` float32 RGB to exact float32 HSV `(H, S, V)` with hue in `[0, 1)`."""
    red, green, blue = rgb[..., 0], rgb[..., 1], rgb[..., 2]
    maximum = numpy.maximum(numpy.maximum(red, green), blue)
    minimum = numpy.minimum(numpy.minimum(red, green), blue)
    delta = maximum - minimum
    nonzero = delta > 0.0
    safe_delta = numpy.where(nonzero, delta, numpy.float32(1.0))

    raw_hue = numpy.where(maximum == red, ((green - blue) / safe_delta) % 6.0, numpy.where(maximum == green, (blue - red) / safe_delta + 2.0, (red - green) / safe_delta + 4.0))
    hue = numpy.where(nonzero, (raw_hue / numpy.float32(6.0)) % numpy.float32(1.0), numpy.float32(0.0))
    saturation = numpy.where(maximum != 0.0, delta / numpy.where(maximum != 0.0, maximum, numpy.float32(1.0)), numpy.float32(0.0))
    return numpy.ascontiguousarray(numpy.stack((hue, saturation, maximum), axis=-1), dtype=numpy.float32)


def warp_plane(plane: NDArray[numpy.float32], x: NDArray[numpy.float32], y: NDArray[numpy.float32], *, filtername: str, filterwidth: float) -> Outcome[NDArray[numpy.float32]]:
    """Warps a float32 plane at pixel coordinates `(x, y)` using `OpenImageIO.ImageBufAlgo.st_warp`."""
    height, width, channels = plane.shape
    s = (x + numpy.float32(0.5)) / numpy.float32(width)
    t = (y + numpy.float32(0.5)) / numpy.float32(height)
    st = OpenImageIO.ImageBuf(numpy.ascontiguousarray(numpy.stack((s, t), axis=-1), dtype=numpy.float32))
    source = OpenImageIO.ImageBuf(numpy.ascontiguousarray(plane, dtype=numpy.float32))
    roi = OpenImageIO.ROI(0, width, 0, height, 0, 1, 0, channels)
    return checked(OpenImageIO.ImageBufAlgo.st_warp(source, st, filtername, filterwidth, flip_t=False, roi=roi)).bind(pixels)


def reconstruct(settings: TemporalDenoise, center: TemporalFrame, previous: TemporalFrame | None = None, following: TemporalFrame | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Motion-compensated temporal reconstruction of `center` from optional previous/following frames preserving center alpha."""
    if center.color.ndim != 3 or center.color.shape[0] == 0 or center.color.shape[1] == 0 or center.color.shape[2] != 4 or center.motion.shape != center.color.shape:
        return Error(Fault.of(ImagingReason.SHAPE_MISMATCH, reconstruct, (center.color.shape, center.motion.shape), member="nonempty (H, W, 4) RGBA color and XYZW motion planes"))
    height, width = center.color.shape[:2]
    mismatched = next((neighbor for neighbor in (previous, following) if neighbor is not None and (neighbor.color.shape != center.color.shape or neighbor.motion.shape != center.color.shape)), None)
    if mismatched is not None:
        return Error(Fault.of(ImagingReason.SHAPE_MISMATCH, reconstruct, (mismatched.color.shape, mismatched.motion.shape), member=f"neighbor matching center shape {center.color.shape}"))

    current_straight = unassociated(center.color)[..., :3]
    current_hsv = rgb_to_hsv(current_straight)
    hue, saturation, value = current_hsv[..., 0], current_hsv[..., 1], current_hsv[..., 2]
    row, column = numpy.ogrid[:height, :width]
    row_f = row.astype(numpy.float32)
    col_f = column.astype(numpy.float32)
    thresholds = numpy.asarray((settings.hue, settings.saturation, settings.value), dtype=numpy.float32)

    def contribution(neighbor: TemporalFrame, toward: int, reverse: int, direction: float) -> Outcome[NDArray[numpy.float32]]:
        vectors = center.motion[..., toward : toward + 2]
        dx, dy = vectors[..., 0], vectors[..., 1]
        y = row_f - numpy.float32(direction) * dy
        x = col_f + numpy.float32(direction) * dx
        inside = (y >= 0.0) & (y <= height - 1.0) & (x >= 0.0) & (x <= width - 1.0)
        safe_x = numpy.where(inside, x, numpy.float32(0.0))
        safe_y = numpy.where(inside, y, numpy.float32(0.0))

        def blended(warped: NDArray[numpy.float32], returned: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            agreed = inside & (warped[..., 3] > 0.0) & numpy.all(numpy.abs(returned - vectors) <= settings.tolerance, axis=-1)
            rgb = unassociated(warped)[..., :3]
            other_hsv = rgb_to_hsv(rgb)
            other_hue, other_sat, other_value = other_hsv[..., 0], other_hsv[..., 1], other_hsv[..., 2]
            spread = numpy.abs(hue - other_hue)
            distances = numpy.stack((numpy.minimum(spread, numpy.float32(1.0) - spread), numpy.abs(saturation * value - other_sat * other_value), numpy.abs(value - other_value)), axis=-1)
            similarity = numpy.divide(thresholds - distances, thresholds, out=numpy.zeros_like(distances), where=thresholds > 0.0)
            weight = numpy.where(agreed, numpy.clip(similarity, 0.0, 1.0).prod(axis=-1) * numpy.float32(settings.max_weight), numpy.float32(0.0)).astype(numpy.float32)
            return numpy.asarray(weight[..., None] * (rgb - current_straight), dtype=numpy.float32)

        return warp_plane(neighbor.color, safe_x, safe_y, filtername="triangle", filterwidth=2.0).bind(
            lambda warped: warp_plane(neighbor.motion[..., reverse : reverse + 2], safe_x, safe_y, filtername="box", filterwidth=1.0).map(lambda returned: blended(warped, returned))
        )

    neighbors = tuple((frame, toward, reverse, direction) for frame, toward, reverse, direction in ((previous, 0, 2, 1.0), (following, 2, 0, -1.0)) if frame is not None)
    if not neighbors:
        return Ok(numpy.ascontiguousarray(center.color, dtype=numpy.float32))
    alpha = center.color[..., 3:4]
    return accumulated(starmap(contribution, neighbors)).map(
        lambda deltas: numpy.ascontiguousarray(numpy.concatenate((sum((alpha * delta for delta in deltas), start=center.color[..., :3]), alpha), axis=-1), dtype=numpy.float32)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TemporalDenoise", "TemporalFrame", "reconstruct", "rgb_to_hsv"]
