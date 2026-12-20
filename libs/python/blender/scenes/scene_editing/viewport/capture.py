"""Frame and capture evaluated camera or 3D View projections."""

from collections.abc import Callable
from functools import partial
from typing import Protocol, Self, TYPE_CHECKING

import bpy
from bpy_extras.view3d_utils import location_3d_to_region_2d
from expression import NOTHING, Option, option, Some
from expression.extra.result import catch
import gpu
from mathutils import Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import HostReason
from rasm.datablocks.evaluation.transforms import matrix_rows
from rasm.editors.drawing.framebuffer import bound_offscreen, captured
from rasm.editors.drawing.offscreen import Offscreen, OffscreenPool
from rasm.editors.drawing.viewport import render_viewport
from rasm.editors.screens.areas import Located
from rasm.records.faults import Fault, Outcome, typed
from rasm.scene_editing.cameras.projection import CameraProjection

if TYPE_CHECKING:
    from rasm.rasters.geometry.frames import Region


class RegionBounds(Protocol):
    """Rectangle in region pixels with an operation preserving its concrete type."""

    @property
    def x(self) -> float:
        """Left coordinate."""

    @property
    def y(self) -> float:
        """Bottom coordinate."""

    @property
    def width(self) -> float:
        """Horizontal extent."""

    @property
    def height(self) -> float:
        """Vertical extent."""

    def located(self, x: float, y: float, width: float, height: float, /) -> Self:
        """Constructs a rectangle of the concrete type from an origin and extent."""


def camera_frame[R: RegionBounds](
    scene: bpy.types.Scene, region: bpy.types.Region, view: bpy.types.RegionView3D, bounds: R, /, *, space: bpy.types.SpaceView3D | None = None, depsgraph: bpy.types.Depsgraph | None = None
) -> Option[R]:
    """Returns the camera's frame clipped to the supplied region bounds."""
    camera = viewport_camera(scene, space) if space is not None else option.of_optional(scene.camera)

    def projected(item: bpy.types.Object) -> Option[R]:
        evaluated = item.evaluated_get(depsgraph) if depsgraph is not None else item
        match evaluated.data:
            case bpy.types.Camera() as lens:
                pose = evaluated.matrix_world.normalized()
                frame = lens.view_frame(scene=scene)
            case _:
                return NOTHING
        corners = tuple(point for corner in frame if isinstance(point := location_3d_to_region_2d(region, view, pose @ corner), Vector))
        if len(corners) != len(frame):
            return NOTHING
        x, y = zip(*(point[:2] for point in corners), strict=True)
        left, bottom = max(bounds.x, min(x)), max(bounds.y, min(y))
        width, height = min(bounds.x + bounds.width, max(x)) - left, min(bounds.y + bounds.height, max(y)) - bottom
        return Some(bounds.located(left, bottom, width, height)) if min(width, height) > 0.0 else NOTHING

    return camera.bind(projected)


def capture_projection(
    scene: bpy.types.Scene, space: bpy.types.SpaceView3D, view: bpy.types.RegionView3D, depsgraph: bpy.types.Depsgraph, size: tuple[int, int], /, *, region: "Region | None" = None
) -> Outcome[CameraProjection]:
    """Projects the viewport's camera frame or live view, optionally filling the output with a normalized subregion."""

    def live() -> Outcome[CameraProjection]:
        return (
            catch(view.view_matrix.inverted, exception=ValueError)()
            .map_error(partial(Fault.of, HostReason.REFUSED, view, member="view matrix"))
            .map(lambda pose: CameraProjection.from_matrices(pose, view.window_matrix, perspective=view.is_perspective))
        )

    camera = viewport_camera(scene, space) if view.view_perspective == "CAMERA" else NOTHING
    rendered = camera.map(lambda held: CameraProjection.of(held, depsgraph, size=size, pixel_aspect=(scene.render.pixel_aspect_x, scene.render.pixel_aspect_y))).default_with(live)
    return rendered.map(partial(_cropped, region)) if region is not None and (max(region.left, region.bottom) > 0.0 or min(region.right, region.top) < 1.0) else rendered


def _cropped(region: "Region", projection: CameraProjection) -> CameraProjection:
    left, bottom, right, top = region.left, region.bottom, region.right, region.top
    sx, sy = 1.0 / max(right - left, 1e-4), 1.0 / max(top - bottom, 1e-4)
    viewport = Matrix(((sx, 0.0, 0.0, sx * (1.0 - left - right)), (0.0, sy, 0.0, sy * (1.0 - bottom - top)), (0.0, 0.0, 1.0, 0.0), (0.0, 0.0, 0.0, 1.0)))
    return msgspec.structs.replace(projection, clip_from_camera=matrix_rows(viewport @ projection.matrix))


def viewport[T](
    pool: OffscreenPool,
    surface: Offscreen,
    at: Located,
    projection: CameraProjection,
    consume: Callable[[gpu.types.GPUOffScreen, gpu.types.Buffer | None], Outcome[T]],
    *,
    scene: bpy.types.Scene | None = None,
    view_layer: bpy.types.ViewLayer | None = None,
    readback: bool = False,
    do_color_management: bool = False,
    draw_background: bool = True,
    draw_overlays: bool = False,
) -> Outcome[T]:
    """Renders a viewport and lends the native target and optional readback buffer through `consume`."""

    def drawn(target: gpu.types.GPUOffScreen, data: gpu.types.Buffer | None) -> Outcome[T]:
        return projection.view.bind(
            lambda view: render_viewport(
                target,
                at,
                at.window.scene if scene is None else scene,
                at.window.view_layer if view_layer is None else view_layer,
                view,
                projection.matrix,
                do_color_management=do_color_management,
                draw_background=draw_background,
                draw_overlays=draw_overlays,
            )
        ).bind(lambda _: consume(target, data))

    return pool.using(surface, drawn, readback=readback)


def viewport_texture[T](
    pool: OffscreenPool,
    surface: Offscreen,
    at: Located,
    projection: CameraProjection,
    consume: Callable[[gpu.types.GPUTexture], Outcome[T]],
    *,
    scene: bpy.types.Scene | None = None,
    view_layer: bpy.types.ViewLayer | None = None,
    do_color_management: bool = False,
    draw_background: bool = True,
    draw_overlays: bool = False,
) -> Outcome[T]:
    """Lends the viewport's resident color texture through the consumer's GPU work."""
    return viewport(
        pool,
        surface,
        at,
        projection,
        lambda target, _: consume(target.texture_color),
        scene=scene,
        view_layer=view_layer,
        do_color_management=do_color_management,
        draw_background=draw_background,
        draw_overlays=draw_overlays,
    )


def read_view3d(
    pool: OffscreenPool,
    surface: Offscreen,
    at: Located,
    camera: bpy.types.Object,
    *,
    scene: bpy.types.Scene | None = None,
    view_layer: bpy.types.ViewLayer | None = None,
    do_color_management: bool = False,
    draw_background: bool = True,
    draw_overlays: bool = False,
) -> Outcome[NDArray[numpy.float32]]:
    """Captures a camera view as owned, top-first RGBA."""
    scene = at.window.scene if scene is None else scene
    view_layer = at.window.view_layer if view_layer is None else view_layer
    render = scene.render

    def read(target: gpu.types.GPUOffScreen, data: gpu.types.Buffer | None) -> Outcome[NDArray[numpy.float32]]:
        with bound_offscreen(target):
            return captured(surface.bounds, data=data)

    with at.override:
        graph = typed(bpy.types.Depsgraph, view_layer, view_layer.depsgraph)
    return graph.bind(lambda depsgraph: CameraProjection.of(camera, depsgraph, size=(surface.width, surface.height), pixel_aspect=(render.pixel_aspect_x, render.pixel_aspect_y))).bind(
        lambda projection: viewport(
            pool,
            surface,
            at,
            projection,
            read,
            scene=scene,
            view_layer=view_layer,
            readback=True,
            do_color_management=do_color_management,
            draw_background=draw_background,
            draw_overlays=draw_overlays,
        )
    )


def viewport_camera(scene: bpy.types.Scene, space: bpy.types.SpaceView3D, /) -> Option[bpy.types.Object]:
    """Returns the local camera or scene camera used by the 3D View."""
    return option.of_optional(space.camera if space.use_local_camera else scene.camera).filter(lambda item: isinstance(item.data, bpy.types.Camera))


__all__ = ["RegionBounds", "camera_frame", "capture_projection", "read_view3d", "viewport", "viewport_camera", "viewport_texture"]
