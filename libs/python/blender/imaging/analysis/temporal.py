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


def reconstruct(settings: TemporalDenoise, center: TemporalFrame, previous: TemporalFrame | None = None, following: TemporalFrame | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Motion-compensated temporal reconstruction of `center` from optional previous/following frames preserving center alpha."""
    match center.color.shape:
        case (height, width, 4) if height and width and center.motion.shape == center.color.shape:
            pass
        case _:
            return Error(Fault.of(ImagingReason.SHAPE_MISMATCH, reconstruct, (center.color.shape, center.motion.shape), member="nonempty (H, W, 4) RGBA color and XYZW motion planes"))

    neighbors = tuple((frame, toward, reverse, direction) for frame, toward, reverse, direction in ((previous, 0, 2, 1.0), (following, 2, 0, -1.0)) if frame is not None)
    match next((frame for frame, *_ in neighbors if frame.color.shape != center.color.shape or frame.motion.shape != center.motion.shape), None):
        case TemporalFrame(color=color, motion=motion):
            return Error(Fault.of(ImagingReason.SHAPE_MISMATCH, reconstruct, (color.shape, motion.shape), member=f"neighbor matching center shape {center.color.shape}"))
        case None if not neighbors:
            return Ok(numpy.ascontiguousarray(center.color, dtype=numpy.float32))
        case None:
            pass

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
        x, y = col_f + direction * dx, row_f - direction * dy
        inside = (y >= 0.0) & (y <= height - 1.0) & (x >= 0.0) & (x <= width - 1.0)
        mapping = OpenImageIO.ImageBuf(numpy.stack(((numpy.where(inside, x, 0.0) + 0.5) / width, (numpy.where(inside, y, 0.0) + 0.5) / height), axis=-1, dtype=numpy.float32))

        def warped(plane: NDArray[numpy.float32], filtername: str, width: float) -> Outcome[NDArray[numpy.float32]]:
            source = OpenImageIO.ImageBuf(numpy.ascontiguousarray(plane))
            return checked(OpenImageIO.ImageBufAlgo.st_warp(source, mapping, filtername, width, flip_t=False)).bind(pixels)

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

        return warped(neighbor.color, "triangle", 2.0).bind(lambda color: warped(neighbor.motion[..., reverse : reverse + 2], "box", 1.0).map(lambda returned: blended(color, returned)))

    alpha = center.color[..., 3:4]
    return accumulated(starmap(contribution, neighbors)).map(
        lambda deltas: numpy.ascontiguousarray(numpy.concatenate((sum((alpha * delta for delta in deltas), start=center.color[..., :3]), alpha), axis=-1), dtype=numpy.float32)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TemporalDenoise", "TemporalFrame", "reconstruct", "rgb_to_hsv"]
