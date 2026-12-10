"""Seeded procedural HDR plates, strided ROI views, subnormal stress frames, perspective charts, and motion triplets."""

from functools import cache
import hashlib
from typing import Literal

from colour import RGB_to_HSV
import numpy as np
import numpy.typing as npt
import PyOpenColorIO
from rasm_imaging import Homography, PublishedChart, Quad, REC709_SCENE
from rasm_testing import settled
from scipy.ndimage import map_coordinates

# --- [TYPES] ----------------------------------------------------------------------------

type Pixels = npt.NDArray[np.float32]
type TemporalPlane = tuple[Pixels, Pixels]

# --- [CONSTANTS] ------------------------------------------------------------------------

_CHART_QUAD = Quad(corners=((0.16, 0.86), (0.84, 0.81), (0.90, 0.17), (0.11, 0.23)))

# --- [OPERATIONS] -----------------------------------------------------------------------


def digest_array(array: npt.NDArray[np.generic], /) -> str:
    """Computes a deterministic 64-bit BLAKE2b digest over shape, dtype, and contiguous bytes."""
    contiguous = np.ascontiguousarray(array)
    hasher = hashlib.blake2b(digest_size=8)
    hasher.update(f"{contiguous.shape}:{contiguous.dtype}".encode())
    hasher.update(contiguous.view(np.uint8).data)
    return hasher.hexdigest()


@cache
def ocio_config() -> PyOpenColorIO.Config:
    """Returns the cached built-in OCIO default configuration."""
    return PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")


@cache
def hdr_plate(height: int, width: int, *, channels: int = 3, strided: bool = False, denormal: bool = False, seed: int = 194) -> npt.NDArray[np.float32]:
    """Generates a deterministic scene-linear float32 image plate across contiguous, strided ROI, and subnormal/HDR regimes."""
    source_h = height * 2 if strided else height
    source_w = width * 2 if strided else width
    rng = np.random.default_rng(seed)
    y = np.linspace(0.0, 1.0, source_h, dtype=np.float32)[:, None]
    x = np.linspace(0.0, 1.0, source_w, dtype=np.float32)[None, :]
    r = 0.04 + 0.85 * x + 0.15 * np.sin(x * 12.0) * np.cos(y * 8.0)
    g = 0.05 + 0.70 * y + 0.20 * np.cos(x * 9.0 + y * 5.0)
    b = 0.06 + 0.60 * (1.0 - 0.5 * (x + y)) + 0.10 * rng.random((source_h, source_w), dtype=np.float32)
    planes = [np.clip(r, 0.0, 1.0), np.clip(g, 0.0, 1.0), np.clip(b, 0.0, 1.0)]
    if channels == 4:
        alpha = np.where((x - 0.5) ** 2 + (y - 0.5) ** 2 < 0.45, 1.0, 0.5).astype(np.float32)
        planes.append(alpha)
    plate = np.stack(planes, axis=-1).astype(np.float32)
    if denormal:
        plate[: source_h // 8, : source_w // 8, :3] = np.float32(1e-40)
        plate[source_h // 4 : source_h // 2, source_w // 4 : source_w // 2, :3] *= np.float32(6.5)
    return plate[::2, ::2] if strided else plate


@cache
def warped_colorchecker(height: int, width: int) -> tuple[npt.NDArray[np.float32], Quad, npt.NDArray[np.float32]]:
    """Renders a deterministic perspective-warped 24-patch ColorChecker Classic RGBA plate and returns `(plate, quad, truth)`."""
    truth = np.asarray(settled(PublishedChart.COLORCHECKER_CLASSIC.values(ocio_config(), REC709_SCENE)), dtype=np.float32)
    (homography,) = settled(Homography.of(_CHART_QUAD)).to_list()
    s = (np.arange(width, dtype=np.float64) + 0.5) / width
    t = 1.0 - (np.arange(height, dtype=np.float64) + 0.5) / height
    grid_s, grid_t = np.meshgrid(s, t)
    uv = homography.to_plane(np.stack((grid_s, grid_t, np.ones_like(grid_s)), axis=-1))
    inside = (uv[..., 2] > 0.0) & (uv[..., 0] >= 0.0) & (uv[..., 0] < 1.0) & (uv[..., 1] >= 0.0) & (uv[..., 1] < 1.0)
    col = np.clip(np.floor(uv[..., 0] * 6).astype(np.intp), 0, 5)
    row = np.clip(np.floor((1.0 - uv[..., 1]) * 4).astype(np.intp), 0, 3)
    plane = np.zeros((height, width, 4), dtype=np.float32)
    plane[inside, :3] = truth[row[inside] * 6 + col[inside]]
    plane[inside, 3] = 1.0
    return plane, _CHART_QUAD, truth


@cache
def temporal_triplet(
    height: int, width: int, *, seed: int = 2026
) -> tuple[tuple[npt.NDArray[np.float32], npt.NDArray[np.float32]], tuple[npt.NDArray[np.float32], npt.NDArray[np.float32]], tuple[npt.NDArray[np.float32], npt.NDArray[np.float32]]]:
    """Builds a 3-frame premultiplied RGBA + XYZW motion-vector triplet with subpixel shifts and disocclusion band."""
    base = hdr_plate(height, width, channels=4, seed=seed)
    rng = np.random.default_rng(seed + 17)
    noise_prev = (rng.normal(0.0, 0.015, size=(height, width, 3))).astype(np.float32)
    noise_next = (rng.normal(0.0, 0.015, size=(height, width, 3))).astype(np.float32)
    current = base.copy()
    current[..., :3] *= current[..., 3:]
    previous = np.roll(base, shift=(1, -1), axis=(0, 1))
    previous[..., :3] = np.clip(previous[..., :3] + noise_prev, 0.0, 2.0) * previous[..., 3:]
    following = np.roll(base, shift=(-1, 2), axis=(0, 1))
    following[..., :3] = np.clip(following[..., :3] + noise_next, 0.0, 2.0) * following[..., 3:]

    motion = np.broadcast_to(np.array((-1.25, 1.0, 2.0, -1.0), dtype=np.float32), (height, width, 4)).copy()
    motion[: height // 10, :, :] = np.array((6.0, -4.0, -6.0, 4.0), dtype=np.float32)
    prev_motion = np.broadcast_to(np.array((0.0, 0.0, -1.25, 1.0), dtype=np.float32), (height, width, 4)).copy()
    next_motion = np.broadcast_to(np.array((2.0, -1.0, 0.0, 0.0), dtype=np.float32), (height, width, 4)).copy()
    return (current, motion), (previous, prev_motion), (following, next_motion)


def _straight(rgba: Pixels, /) -> Pixels:
    alpha = rgba[..., 3:]
    rgb = rgba[..., :3]
    return np.divide(rgb, alpha, out=np.zeros_like(rgb), where=alpha > 0)


def reconstruct_temporal(
    center: TemporalPlane,
    previous: TemporalPlane | None,
    following: TemporalPlane | None,
    *,
    hue_threshold: float = 0.1,
    saturation_threshold: float = 0.05,
    value_threshold: float = 0.05,
    max_weight: float = 0.25,
    tolerance: float = 1.0,
) -> Pixels:
    """Motion-compensated 2-neighbor HSV-gated reconstruction matching Darkroom's `temporal_denoise` kernel."""
    color, motion = center
    current = _straight(color)
    hue, saturation, value = np.moveaxis(RGB_to_HSV(current), -1, 0)
    height, width = color.shape[:2]
    row, column = np.ogrid[:height, :width]
    thresholds = np.asarray((hue_threshold, saturation_threshold, value_threshold), dtype=np.float32)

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
        agreed = inside & (warped[..., 3] > 0) & np.all(np.abs(returned - vectors) <= tolerance, axis=-1)
        rgb = _straight(warped)
        other_hue, other_sat, other_value = np.moveaxis(RGB_to_HSV(rgb), -1, 0)
        spread = np.abs(hue - other_hue)
        distances = np.stack((np.minimum(spread, 1.0 - spread), np.abs(saturation * value - other_sat * other_value), np.abs(value - other_value)), axis=-1)
        similarity = np.divide(thresholds - distances, thresholds, out=np.zeros_like(distances), where=thresholds > 0)
        weight = np.where(agreed, np.clip(similarity, 0, 1).prod(axis=-1) * max_weight, 0).astype(np.float32)
        return weight[..., None] * (rgb - current)

    alpha = color[..., 3:]
    result = color.copy()
    for neighbor, toward, reverse, direction in ((previous, 0, 2, 1.0), (following, 2, 0, -1.0)):
        if neighbor is not None:
            result[..., :3] += alpha * contribution(neighbor, toward, reverse, direction)
    return result


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Pixels", "TemporalPlane", "digest_array", "hdr_plate", "ocio_config", "reconstruct_temporal", "temporal_triplet", "warped_colorchecker"]
