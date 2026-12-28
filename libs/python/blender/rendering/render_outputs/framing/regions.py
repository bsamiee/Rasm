"""Render dimensions, pixel aspect, and camera and data windows."""

from fractions import Fraction
import math
from typing import ClassVar, Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import gpu
import msgspec
import numpy
import OpenImageIO

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.resources.textures import ensure_gpu
from rasm.rasters.geometry.frames import Raster, Rectangle
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import NonNegative
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

RESOLUTION: Final = Descriptor.of(bpy.types.RenderSettings, ("resolution_x",), bpy.types.IntProperty).prop
INTERACTIVE_GPU_LIMIT: Final = 8192
EDGES: Final = (("left", "border_min_x"), ("bottom", "border_min_y"), ("right", "border_max_x"), ("top", "border_max_y"))

# --- [TYPES] ----------------------------------------------------------------------------


class Whole(Case, frozen=True, kw_only=True):
    """Whole frame grown on each side by overscan."""

    overscan: NonNegative = 0.0


class RenderRegion(Case, frozen=True, kw_only=True, tag="Border"):
    """Render border rectangle, rendered alone."""

    region: Rectangle = Rectangle()
    crop: bool = False


type Extents = Whole | RenderRegion


class Framing(msgspec.Struct, frozen=True, kw_only=True):
    """Frame size, aspect, density, and render extent, each size member named as the host names it."""

    native: ClassVar[tuple[str, ...]] = ("resolution_x", "resolution_y", "resolution_percentage", "pixel_aspect_x", "pixel_aspect_y")
    resolution_x: int
    resolution_y: int
    resolution_percentage: int
    pixel_aspect_x: float
    pixel_aspect_y: float
    density: float
    extent: Extents = Whole()

    @classmethod
    def of(cls, render: bpy.types.RenderSettings, overscan: float = 0.0) -> Self:
        """Reads native framing, its render border when on, else the whole frame grown by `overscan`."""
        extent = RenderRegion(region=Rectangle(**{field: getattr(render, member) for field, member in EDGES}), crop=render.use_crop_to_border) if render.use_border else Whole(overscan=overscan)
        return cls(**{member: getattr(render, member) for member in cls.native}, density=render.ppm_factor / render.ppm_base, extent=extent)

    @property
    def size(self) -> tuple[int, int]:
        """Frame pixels after percentage, each axis floored."""
        return self.resolution_x * self.resolution_percentage // 100, self.resolution_y * self.resolution_percentage // 100

    @property
    def pixel_aspect(self) -> float:
        """Displayed width over height of one pixel."""
        return self.pixel_aspect_x / self.pixel_aspect_y

    @property
    def aspect(self) -> Option[float]:
        """Displayed width over height after native percentage rounding, Nothing for a zero-pixel axis."""
        width, height = self.size
        return Some(width * self.pixel_aspect / height) if width > 0 and height > 0 else NOTHING

    @property
    def padding(self) -> tuple[int, int]:
        """Overscan pixels beyond each edge per axis."""
        width, height = self.size
        match self.extent:
            case Whole(overscan=overscan):
                fraction = Fraction(overscan)
                return round(width * fraction), round(height * fraction)
            case RenderRegion():
                return 0, 0

    @property
    def bounds(self) -> tuple[tuple[int, int], OpenImageIO.ROI]:
        """Canvas the render writes and the window of it the camera frame's rendered pixels fill, rows top first, borders in Blender's float32 region arithmetic."""
        (width, height), (pad_x, pad_y) = self.size, self.padding
        match self.extent:
            case Whole():
                return (width + 2 * pad_x, height + 2 * pad_y), OpenImageIO.ROI(pad_x, pad_x + width, pad_y, pad_y + height)
            case RenderRegion(region=region):
                across, up = numpy.float32(width), numpy.float32(height)
                low, high = int(numpy.float32(region.bottom) * up), int(numpy.float32(region.top) * up)
                return (width, height), OpenImageIO.ROI(int(numpy.float32(region.left) * across), int(numpy.float32(region.right) * across), height - high, height - low)

    def pixels(self) -> tuple[int, int]:
        """Returns the pixels a render covers, the canvas of a whole frame and the window of a border."""
        canvas, window = self.bounds
        return (window.width, window.height) if isinstance(self.extent, RenderRegion) else canvas

    def rasters(self, camera: Self) -> tuple[Raster, Raster]:
        """Builds data and original camera rasters from positive native dimensions and pixel windows."""
        (width, height), (camera_width, camera_height) = self.size, camera.size
        aspect, camera_aspect, (canvas, window) = self.pixel_aspect, camera.pixel_aspect, self.bounds
        greater = max(camera_width * camera_aspect, camera_height)
        offset_x, offset_y = (camera_width * camera_aspect - width * aspect) / 2, (camera_height - height) / 2
        original = Raster(bounds=Rectangle(right=camera_width * camera_aspect / greater, top=camera_height / greater), shape=(camera_height, camera_width))

        def data(bounds: tuple[int, int, int, int], shape: tuple[int, int]) -> Raster:
            left, bottom, right, top = bounds
            return Raster(
                bounds=Rectangle(left=(left * aspect + offset_x) / greater, bottom=(bottom + offset_y) / greater, right=(right * aspect + offset_x) / greater, top=(top + offset_y) / greater),
                shape=shape,
            )

        match self.extent:
            case Whole():
                current = data((-window.xbegin, window.yend - canvas[1], canvas[0] - window.xbegin, window.yend), (canvas[1], canvas[0]))
            case RenderRegion(crop=True):
                current = data((window.xbegin, height - window.yend, window.xend, height - window.ybegin), (window.height, window.width))
            case RenderRegion():
                current = data((0, 0, width, height), (height, width))
        return current, original

    def scaled(self, ratio: Fraction) -> Self:
        """Returns the framing at full percentage with each frame side scaled by `ratio`, rounded up to a whole pixel."""
        width, height = self.size
        return msgspec.structs.replace(self, resolution_x=math.ceil(width * ratio), resolution_y=math.ceil(height * ratio), resolution_percentage=100)

    def rendered(self) -> Outcome[tuple[Self, tuple[int, int]]]:
        """Validates pixels, folding overscan into resolution within the host's resolution bounds."""
        match self.pixels():
            case pixels if min(pixels) < 1:
                return Error(Fault.of(Reason.OUTSIDE, type(self), pixels, member="at least 1 pixel per side"))
            case pixels if not any(self.padding):
                return Ok((self, pixels))
            case pixels if RESOLUTION.hard_min <= min(pixels) <= max(pixels) <= RESOLUTION.hard_max:
                return Ok((msgspec.structs.replace(self, resolution_x=pixels[0], resolution_y=pixels[1], resolution_percentage=100, extent=Whole()), pixels))
            case pixels:
                return Error(Fault.of(Reason.OUTSIDE, type(self), pixels, member=f"{RESOLUTION.hard_min} to {RESOLUTION.hard_max} pixels per side with overscan"))

    def growth(self, camera: bpy.types.Camera) -> Option[Fraction]:
        """Returns exact native view-factor growth, Nothing for a zero-pixel fit axis."""
        (width, height), (pad_x, pad_y) = self.size, self.padding
        aspect = Fraction(self.pixel_aspect_x) / Fraction(self.pixel_aspect_y)

        def fitted(across: int, up: int) -> Fraction:
            horizontal, vertical = Fraction(across), Fraction(up) / aspect
            return {"HORIZONTAL": horizontal, "VERTICAL": vertical}.get(camera.sensor_fit, max(horizontal, vertical))

        base = fitted(width, height)
        return Some(fitted(width + 2 * pad_x, height + 2 * pad_y) / base) if base else NOTHING

    def snapshot(self, ppm_base: float) -> Snapshot:
        """Returns native framing settings keeping user's density unit."""
        extent: dict[RnaPath, Value]
        match self.extent:
            case RenderRegion(region=region, crop=crop):
                extent = {**{(member,): getattr(region, field) for field, member in EDGES}, ("use_crop_to_border",): crop, ("use_border",): True}
            case Whole():
                extent = {("use_border",): False}
        native: dict[RnaPath, Value] = {(member,): getattr(self, member) for member in self.native}
        return Snapshot.of(bpy.types.RenderSettings, {**native, ("ppm_factor",): self.density * ppm_base, **extent})


# --- [OPERATIONS] -----------------------------------------------------------------------


def gpu_texture_limit() -> int:
    """Reads the device limit after acquiring the background context when necessary."""
    return ensure_gpu().map(lambda _: gpu.capabilities.max_texture_size_get()).to_option().filter(lambda limit: limit > 0).default_value(INTERACTIVE_GPU_LIMIT)


def capacity(scene: bpy.types.Scene, size: tuple[int, int], *, interactive: bool = False) -> Outcome[None]:
    """Checks texture allocation or the full GPU canvas for a native interactive invocation."""
    match scene.render.compositor_device, interactive:
        case "GPU", True:
            bound = min(gpu_texture_limit(), INTERACTIVE_GPU_LIMIT)
        case "GPU", False:
            bound = gpu_texture_limit()
        case _:
            bound = 32768
    return (
        Ok(size)
        .filter_with(lambda held: max(held) <= bound, lambda held: Fault.of(Reason.OUTSIDE, "Compositor canvas", " x ".join(map(str, held)), member=f"at most {bound} pixels per side"))
        .map(lambda _: None)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RESOLUTION", "Extents", "Framing", "RenderRegion", "Whole", "capacity", "gpu_texture_limit"]
