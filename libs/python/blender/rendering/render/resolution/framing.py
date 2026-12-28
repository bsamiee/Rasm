"""Size of a scene's frame, the part of it that renders, overscan past its edges, and the pixel grids it stands on."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from fractions import Fraction
from functools import partial
from itertools import chain, combinations
import math
from typing import ClassVar, Final, Self

import bpy
from bpy_extras.object_utils import world_to_camera_view
from expression import Error, NOTHING, Ok, Option, option, Some
from mathutils import Vector
import msgspec
import numpy
import OpenImageIO

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import RevertibleEdit
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.rasters.frames import Raster, Rectangle
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import NonNegative
from rasm.records.transactions import unwrap
from rasm.render.cameras import render_cameras

# --- [VALUES] ---------------------------------------------------------------------------

RESOLUTION: Final = Descriptor.of(bpy.types.RenderSettings, "resolution_x", bpy.types.IntProperty).prop
EDGES: Final = (("left", "border_min_x"), ("bottom", "border_min_y"), ("right", "border_max_x"), ("top", "border_max_y"))

# --- [TYPES] ----------------------------------------------------------------------------


class Framing(msgspec.Struct, frozen=True, kw_only=True):
    """Size, aspect and density of a frame, each member named as Blender names it, and how much of it renders.

    All of it renders, grown on each side by the share `overscan`, or the part inside `border`, whose picture is cropped to it where `crop` is set.
    """

    native: ClassVar[tuple[str, ...]] = ("resolution_x", "resolution_y", "resolution_percentage", "pixel_aspect_x", "pixel_aspect_y")
    resolution_x: int
    resolution_y: int
    resolution_percentage: int
    pixel_aspect_x: float
    pixel_aspect_y: float
    density: float
    overscan: NonNegative = 0.0
    border: Rectangle | None = None
    crop: bool = False

    @classmethod
    def of(cls, render: bpy.types.RenderSettings, overscan: float = 0.0) -> Self:
        """Reads the frame of a scene, grown by `overscan` where it renders no border alone."""
        border = Rectangle(**{field: getattr(render, member) for field, member in EDGES}) if render.use_border else None
        size = {member: getattr(render, member) for member in cls.native}
        return cls(**size, density=render.ppm_factor / render.ppm_base, overscan=overscan if border is None else 0.0, border=border, crop=render.use_crop_to_border)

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
        (width, height), share = self.size, Fraction(self.overscan if self.border is None else 0)
        return round(width * share), round(height * share)

    @property
    def bounds(self) -> tuple[tuple[int, int], OpenImageIO.ROI]:
        """Canvas the render writes and the window of it the camera frame's rendered pixels fill, rows top first, borders in Blender's float32 region arithmetic."""
        (width, height), (pad_x, pad_y) = self.size, self.padding
        match self.border:
            case None:
                return (width + 2 * pad_x, height + 2 * pad_y), OpenImageIO.ROI(pad_x, pad_x + width, pad_y, pad_y + height)
            case region:
                across, up = numpy.float32(width), numpy.float32(height)
                low, high = int(numpy.float32(region.bottom) * up), int(numpy.float32(region.top) * up)
                return (width, height), OpenImageIO.ROI(int(numpy.float32(region.left) * across), int(numpy.float32(region.right) * across), height - high, height - low)

    def pixels(self) -> tuple[int, int]:
        """Returns the pixels a render covers, the canvas of a whole frame and the window of a border."""
        canvas, window = self.bounds
        return canvas if self.border is None else (window.width, window.height)

    @property
    def picture_size(self) -> tuple[int, int]:
        """Pixels of the picture a render writes, the full frame around a border that does not crop it."""
        return self.pixels() if self.border is None or self.crop else self.size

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

        match self.border:
            case None:
                current = data((-window.xbegin, window.yend - canvas[1], canvas[0] - window.xbegin, window.yend), (canvas[1], canvas[0]))
            case _ if self.crop:
                current = data((window.xbegin, height - window.yend, window.xend, height - window.ybegin), (window.height, window.width))
            case _:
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
                return Ok(msgspec.structs.replace(self, resolution_x=pixels[0], resolution_y=pixels[1], resolution_percentage=100, overscan=0.0))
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
        """Returns the render settings of the frame and its border, the density in the unit the scene states it in."""
        native: dict[str, Value] = {member: getattr(self, member) for member in self.native}
        return Snapshot.of(bpy.types.RenderSettings, {**native, "ppm_factor": self.density * ppm_base, **bordered(self.border, crop=self.crop)})


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [BORDER]


def bordered(border: Rectangle | None, /, *, crop: bool) -> Mapping[str, Value]:
    """Returns the render settings of a border, cropped to it where `crop` is set, or those that turn it off for `None`."""
    return {"use_border": False} if border is None else {**{member: getattr(border, field) for field, member in EDGES}, "use_crop_to_border": crop, "use_border": True}


def pixel_region(pixels: tuple[int, int, int, int], size: tuple[int, int], /) -> Rectangle:
    """Returns the part of a frame of `size` columns and rows that is a rectangle of its pixels, for `RenderCall.region` or a render border.

    Blender multiplies it by the size in single precision and drops the fraction, so each edge lies in the middle of its pixel.

    Args:
        pixels: Left, bottom, width and height, from the bottom left of the frame.
        size: Columns and rows of the frame.
    """
    (x, y, width, height), (across, up) = pixels, size
    return Rectangle(left=(x + 0.5) / across, bottom=(y + 0.5) / up, right=min((x + width + 0.5) / across, 1.0), top=min((y + height + 0.5) / up, 1.0))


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


# --- [OVERSCAN]


def _edit(namespace: str, /) -> RevertibleEdit[Framing]:
    return RevertibleEdit.of(namespace, "framing_recovery", Framing)


def _widened(camera: bpy.types.Camera, factor: float, /) -> Option[Snapshot]:
    """Returns a wider camera that keeps the center of its view and its stereo convergence, Nothing for a panoramic one."""
    match camera.type, camera.sensor_fit:
        case "ORTHO", _:
            optics = ("ortho_scale",)
        case "PERSP", "VERTICAL":
            optics = ("sensor_width", "sensor_height")
        case "PERSP", _:
            optics = ("sensor_width",)
        case _:
            return NOTHING
    return Some(Snapshot.of(bpy.types.Camera, {**{name: getattr(camera, name) * factor for name in optics}, "shift_x": camera.shift_x / factor, "shift_y": camera.shift_y / factor}))


def add_overscan(scene: bpy.types.Scene, share: float, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[Framing]:
    """Grows the frame of a scene past every edge, so an effect that moves or blurs the picture finds something to draw there.

    Every camera the scene renders through widens to keep its view, and the camera frame stays the same pixels in the middle. The scene keeps what it was in the file, so `remove_overscan`
    takes it back in a later session too. A scene that is grown already, or renders a border alone, stays as it is.

    Args:
        scene: Scene to grow.
        share: Part of each side added past its two edges, 0.1 for a tenth.
        namespace: Owner of the stored state, an add-on's `manifest.id` or a script's own.
        scope: Scope that takes the change back when it closes.

    Returns:
        The framing the scene renders now, or the fault of a size Blender refuses or a scene without a camera.
    """

    def grown(before: Option[Framing]) -> Outcome[Framing]:
        current = Framing.of(scene.render, share)
        base = current if before.is_none() else msgspec.structs.replace(current, overscan=0.0)

        def widen(cameras: Iterable[bpy.types.Camera]) -> Iterable[tuple[bpy.types.Camera, Snapshot]]:
            return ((camera, lens) for camera in cameras for factor in base.growth(camera).to_list() for lens in _widened(camera, float(factor)).to_list())

        def written(frame: Framing) -> Outcome[Framing]:
            if not any(base.padding):
                return Ok(frame)
            size = (scene.render, frame.snapshot(scene.render.ppm_base))
            return render_cameras(scene).bind(lambda cameras: _edit(namespace).apply(scene, (size, *widen(cameras)), detail=base, scope=scope)).map(lambda _: frame)

        return base.rendered().bind(written)

    return _edit(namespace).detail(scene).bind(grown)


def remove_overscan(scene: bpy.types.Scene, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
    """Gives a scene and its cameras the frame they had before overscan, apart from what someone changed since, answering whether it was grown."""
    return _edit(namespace).revert(scene, scope=scope).map(lambda report: report is not None)


def base_framing(scene: bpy.types.Scene, namespace: str, /) -> Outcome[Framing | None]:
    """Returns the framing a scene had before overscan grew it, `None` where nothing did."""
    return _edit(namespace).detail(scene).map(lambda held: held.to_optional())


# --- [PIXEL_GRIDS]


def _stated(namespace: str, /) -> RecordProperty[tuple[Raster, Raster]]:
    return RecordProperty.of(namespace, "stated_rasters", msgspec.msgpack.Decoder(tuple[Raster, Raster]))


def state_rasters(scope: ExitStack, scene: bpy.types.Scene, namespace: str, rasters: tuple[Raster, Raster], /) -> Outcome[None]:
    """States a scene's data and camera grids until the scope unwinds, for one that shows a part of another scene's frame."""
    held = _stated(namespace)
    return held.write(scene, rasters).map(lambda _: scope.callback(lambda: unwrap(held.remove(scene)))).map(lambda _: None)


def stated_rasters(scene: bpy.types.Scene, namespace: str, /) -> Outcome[tuple[Raster, Raster] | None]:
    """Returns the data and camera grids a scene states, `None` for one that renders its own frame."""
    return _stated(namespace).read(scene).map(lambda held: held.to_optional())


def render_rasters(scene: bpy.types.Scene, namespace: str, /) -> Outcome[tuple[Raster, Raster]]:
    """Returns the data and camera grids a scene states, else those of the pixels it renders, overscan around the camera frame included."""

    def framed() -> Outcome[tuple[Raster, Raster]]:
        current = Framing.of(scene.render)
        return combined(current.rendered(), base_framing(scene, namespace)).map(lambda _, base: current.rasters(base or current))

    return stated_rasters(scene, namespace).bind(lambda stated: option.of_optional(stated).map(Ok).default_with(framed))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Framing", "add_overscan", "base_framing", "pixel_region", "projected_region", "remove_overscan", "render_rasters", "stated_rasters"]
