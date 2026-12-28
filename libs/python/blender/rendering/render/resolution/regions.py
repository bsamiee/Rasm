"""Size of a scene's frame, the part of it that renders, and the pixel grids both stand on."""

from collections.abc import Iterable, Mapping
from fractions import Fraction
from functools import partial
from itertools import chain, combinations
import math
from typing import ClassVar, Final, Self

import bpy
from bpy_extras.object_utils import world_to_camera_view
from expression import Error, NOTHING, Ok, Option, Some
from mathutils import Vector
import msgspec
import numpy
import OpenImageIO

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.rasters.frames import Raster, Rectangle
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import NonNegative
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

RESOLUTION: Final = Descriptor.of(bpy.types.RenderSettings, "resolution_x", bpy.types.IntProperty).prop
EDGES: Final = (("left", "border_min_x"), ("bottom", "border_min_y"), ("right", "border_max_x"), ("top", "border_max_y"))

# --- [TYPES] ----------------------------------------------------------------------------


class Whole(Case, frozen=True, kw_only=True):
    """Whole frame grown on each side by overscan."""

    overscan: NonNegative = 0.0


class RenderRegion(Case, frozen=True, kw_only=True):
    """Render border, which renders one part of the frame, cropped to it where `crop` is set."""

    region: Rectangle = Rectangle()
    crop: bool = False

    @property
    def members(self) -> Mapping[str, Value]:
        """Render settings of the border."""
        return {**{member: getattr(self.region, field) for field, member in EDGES}, "use_crop_to_border": self.crop, "use_border": True}


class Framing(msgspec.Struct, frozen=True, kw_only=True):
    """Frame size, aspect, density, and render extent, each size member named as the host names it."""

    native: ClassVar[tuple[str, ...]] = ("resolution_x", "resolution_y", "resolution_percentage", "pixel_aspect_x", "pixel_aspect_y")
    resolution_x: int
    resolution_y: int
    resolution_percentage: int
    pixel_aspect_x: float
    pixel_aspect_y: float
    density: float
    extent: Whole | RenderRegion = Whole()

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

    @property
    def picture_size(self) -> tuple[int, int]:
        """Pixels of the picture a render writes, the full frame around a border that does not crop it."""
        return self.size if isinstance(self.extent, RenderRegion) and not self.extent.crop else self.pixels()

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

    def rendered(self) -> Outcome[Self]:
        """Returns the framing Blender renders, overscan folded into the resolution, refusing one outside its limits."""
        match self.pixels():
            case pixels if min(pixels) < 1:
                return Error(Fault.of(Reason.OUTSIDE, type(self), pixels, member="at least 1 pixel per side"))
            case _ if not any(self.padding):
                return Ok(self)
            case pixels if RESOLUTION.hard_min <= min(pixels) <= max(pixels) <= RESOLUTION.hard_max:
                return Ok(msgspec.structs.replace(self, resolution_x=pixels[0], resolution_y=pixels[1], resolution_percentage=100, extent=Whole()))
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
        extent = self.extent.members if isinstance(self.extent, RenderRegion) else {"use_border": False}
        native: dict[str, Value] = {member: getattr(self, member) for member in self.native}
        return Snapshot.of(bpy.types.RenderSettings, {**native, "ppm_factor": self.density * ppm_base, **extent})


# --- [OPERATIONS] -----------------------------------------------------------------------


def projected_region(scene: bpy.types.Scene, objects: Iterable[bpy.types.Object]) -> Outcome[Rectangle]:
    """Returns the part of the frame objects cover as the scene camera sees them, for `RenderCall.region` or a render border.

    Args:
        scene: Scene whose camera looks at them.
        objects: Objects by the bounds of each, what lies before or behind the camera's clip planes left out.

    Returns:
        The rectangle in shares of the frame, or the fault of a scene without a camera or of objects outside its frame.
    """
    camera = scene.camera
    if camera is None or not isinstance(optics := camera.data, bpy.types.Camera):
        return Error(Fault.of(BlenderReason.REQUIRED, scene, member="camera"))
    view = camera.matrix_world.normalized().inverted_safe()
    near, far = optics.clip_start, optics.clip_end

    def clipped_bounds(item: bpy.types.Object) -> Iterable[Vector]:
        world = item.matrix_world
        corners = tuple(world @ Vector(corner) for corner in item.bound_box)
        samples = tuple((-(view @ corner).z, corner) for corner in corners)
        return (
            *(point for depth, point in samples if near <= depth <= far),
            *(
                a.lerp(b, (plane - low) / (high - low))
                for first, second in combinations(samples, 2)
                for (low, a), (high, b) in (sorted((first, second), key=lambda row: row[0]),)
                for plane in (near, far)
                if low < plane < high
            ),
        )

    points = tuple(world_to_camera_view(scene, camera, point).to_tuple() for point in chain.from_iterable(map(clipped_bounds, objects)))
    region = Some(Rectangle.bounding(numpy.clip(numpy.asarray(points), 0.0, 1.0))) if points else NOTHING
    return region.filter(lambda rect: rect.left < rect.right and rect.bottom < rect.top).to_result_with(partial(Fault.of, BlenderReason.REQUIRED, scene, member="selection in the camera frame"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Framing", "RenderRegion", "Whole", "projected_region"]
