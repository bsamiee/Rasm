"""Motion-compensated multi-frame temporal denoiser using pure float32 NumPy HSV, OpenImageIO `st_warp`, and straight-alpha unassociation."""

from functools import partial
from itertools import starmap
from typing import Annotated

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
from rasm.rasters.errors import RasterReason

from rasm.rasters.files.buffers import checked, pixels, unassociated
from rasm.records.faults import accumulated, Fault, Outcome
from rasm.records.fields import NonNegative
from rasm.records.structs import ArrayRecord

# --- [TYPES] ----------------------------------------------------------------------------


class TemporalDenoise(msgspec.Struct, frozen=True, kw_only=True):
    """Perceptual HSV rejection thresholds, neighbor blend ceiling, and bidirectional flow tolerance."""

    hue: NonNegative = 0.1
    saturation: NonNegative = 0.05
    value: NonNegative = 0.05
    max_weight: Annotated[float, msgspec.Meta(ge=0.0, le=1.0 / 3.0)] = 0.3
    tolerance: NonNegative = 1.0


class TemporalFrame(ArrayRecord, frozen=True, kw_only=True, eq=False):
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

    raw_hue = numpy.select((maximum == red, maximum == green), (((green - blue) / safe_delta) % 6.0, (blue - red) / safe_delta + 2.0), default=(red - green) / safe_delta + 4.0)
    hue = numpy.where(nonzero, (raw_hue / numpy.float32(6.0)) % numpy.float32(1.0), numpy.float32(0.0))
    saturation = numpy.divide(delta, maximum, out=numpy.zeros_like(delta), where=maximum != 0.0)
    return numpy.ascontiguousarray(numpy.stack((hue, saturation, maximum), axis=-1), dtype=numpy.float32)


def reconstruct(settings: TemporalDenoise, center: TemporalFrame, previous: TemporalFrame | None = None, following: TemporalFrame | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Motion-compensated temporal reconstruction of `center` from optional previous/following frames preserving center alpha."""
    match center.color.shape:
        case (height, width, 4) if height and width and center.motion.shape == center.color.shape:
            pass
        case _:
            return Error(Fault.of(RasterReason.SHAPE_MISMATCH, reconstruct, (center.color.shape, center.motion.shape), member="nonempty (H, W, 4) RGBA color and XYZW motion planes"))

    neighbors = tuple((frame, toward, direction) for frame, toward, direction in ((previous, 0, 1.0), (following, 2, -1.0)) if frame is not None)
    match next((frame for frame, *_ in neighbors if frame.color.shape != center.color.shape or frame.motion.shape != center.motion.shape), None):
        case TemporalFrame(color=color, motion=motion):
            return Error(Fault.of(RasterReason.SHAPE_MISMATCH, reconstruct, (color.shape, motion.shape), member=f"neighbor matching center shape {center.color.shape}"))
        case None if not neighbors:
            return Ok(numpy.ascontiguousarray(center.color, dtype=numpy.float32))
        case None:
            pass

    current_straight = unassociated(center.color)[..., :3]
    hue, saturation, value = numpy.moveaxis(rgb_to_hsv(current_straight), -1, 0)
    row, column = numpy.arange(height, dtype=numpy.float32)[:, None], numpy.arange(width, dtype=numpy.float32)
    thresholds = numpy.asarray((settings.hue, settings.saturation, settings.value), dtype=numpy.float32)

    def blended(inside: NDArray[numpy.bool], vectors: NDArray[numpy.float32], warped: NDArray[numpy.float32], returned: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
        agreed = inside & (warped[..., 3] > 0.0) & numpy.all(numpy.abs(returned - vectors) <= settings.tolerance, axis=-1)
        rgb = unassociated(warped)[..., :3]
        other_hue, other_sat, other_value = numpy.moveaxis(rgb_to_hsv(rgb), -1, 0)
        spread = numpy.abs(hue - other_hue)
        distances = numpy.stack((numpy.minimum(spread, 1.0 - spread), numpy.abs(saturation * value - other_sat * other_value), numpy.abs(value - other_value)), axis=-1)
        numpy.subtract(thresholds, distances, out=distances)
        active = thresholds > 0.0
        numpy.divide(distances, thresholds, out=distances, where=active)
        distances[..., ~active] = 0.0
        weight = numpy.clip(distances, 0.0, 1.0, out=distances).prod(axis=-1, keepdims=True) * numpy.float32(settings.max_weight)
        delta = numpy.zeros_like(rgb)
        numpy.multiply(weight, rgb - current_straight, out=delta, where=agreed[..., None] & (weight > 0.0))
        return delta

    def contribution(neighbor: TemporalFrame, toward: int, direction: float) -> Outcome[NDArray[numpy.float32]]:
        vectors = center.motion[..., toward : toward + 2]
        dx, dy = numpy.moveaxis(vectors, -1, 0)
        x, y = column + direction * dx, row - direction * dy
        inside = (y >= 0.0) & (y <= height - 1.0) & (x >= 0.0) & (x <= width - 1.0)
        mapping = OpenImageIO.ImageBuf(numpy.stack(((numpy.where(inside, x, 0.0) + 0.5) / width, (numpy.where(inside, y, 0.0) + 0.5) / height), axis=-1, dtype=numpy.float32))
        reverse = 2 - toward
        match _warped(mapping, neighbor.color, "triangle", 2.0):
            case Error() as fault:
                return fault
            case Ok(color):
                return _warped(mapping, neighbor.motion[..., reverse : reverse + 2], "box", 1.0).map(partial(blended, inside, vectors, color))

    alpha = center.color[..., 3:4]

    def composited(deltas: tuple[NDArray[numpy.float32], ...]) -> NDArray[numpy.float32]:
        rgb = sum((alpha * delta for delta in deltas), start=center.color[..., :3])
        return numpy.ascontiguousarray(numpy.concatenate((rgb, alpha), axis=-1), dtype=numpy.float32)

    return accumulated(starmap(contribution, neighbors)).map(composited)


def _warped(mapping: OpenImageIO.ImageBuf, plane: NDArray[numpy.float32], filtername: str, width: float) -> Outcome[NDArray[numpy.float32]]:
    source = OpenImageIO.ImageBuf(numpy.ascontiguousarray(plane))
    return checked(OpenImageIO.ImageBufAlgo.st_warp(source, mapping, filtername, width, flip_t=False)).bind(pixels)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TemporalDenoise", "TemporalFrame", "reconstruct", "rgb_to_hsv"]
