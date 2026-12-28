"""Frame and capture evaluated camera or 3D View projections."""

from collections.abc import Callable
from typing import TypedDict, Unpack

import bpy
from bpy_extras.view3d_utils import location_3d_to_region_2d
from expression import NOTHING, Ok, Option, option, Some
import gpu
from mathutils import Vector
import numpy
from numpy.typing import NDArray

from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.editors.drawing.framebuffer import pixel_projection, read_pixels
from rasm.editors.drawing.offscreen import Offscreen, OffscreenPool, render_viewport
from rasm.editors.rectangles import Rect
from rasm.editors.screens.areas import EditorArea
from rasm.rasters.geometry.frames import Rectangle
from rasm.records.faults import Outcome
from rasm.scene_editing.cameras.projection import CameraProjection

# --- [TYPES] ----------------------------------------------------------------------------


class ViewportOptions(TypedDict, total=False):
    """Scene and drawing choices of a viewport capture. Omitted choices use the window's scene and view layer, draw the background, and skip overlays and color management."""

    scene: bpy.types.Scene | None
    view_layer: bpy.types.ViewLayer | None
    do_color_management: bool
    draw_background: bool
    draw_overlays: bool


# --- [OPERATIONS] -----------------------------------------------------------------------


def camera_frame(
    scene: bpy.types.Scene, region: bpy.types.Region, view: bpy.types.RegionView3D, bounds: Rect, /, *, space: bpy.types.SpaceView3D | None = None, depsgraph: bpy.types.Depsgraph | None = None
) -> Option[Rect]:
    """Returns the camera's frame clipped to the supplied region bounds."""
    camera = viewport_camera(scene, space) if space is not None else option.of_optional(scene.camera)

    def projected(item: bpy.types.Object) -> Option[Rect]:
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
        return Some(Rect.bounding((point.x, point.y) for point in corners).intersection(bounds)).filter(lambda shown: min(shown.width, shown.height) > 0.0)

    return camera.bind(projected)


def capture_projection(
    scene: bpy.types.Scene, space: bpy.types.SpaceView3D, view: bpy.types.RegionView3D, depsgraph: bpy.types.Depsgraph, size: tuple[int, int], /, *, region: Rectangle | None = None
) -> Outcome[CameraProjection]:
    """Projects the viewport's camera frame or live view, optionally filling the output with a normalized subregion."""
    camera = viewport_camera(scene, space) if view.view_perspective == "CAMERA" else NOTHING
    render = scene.render
    projection = camera.map(lambda held: CameraProjection.of(held, depsgraph, size=size, pixel_aspect=(render.pixel_aspect_x, render.pixel_aspect_y))).default_with(
        lambda: CameraProjection.for_view(view)
    )
    if region is None or (region.left <= 0.0 and region.bottom <= 0.0 and region.right >= 1.0 and region.top >= 1.0):
        return projection
    return projection.map(lambda shot: shot.cropped(region))


def viewport[T](
    pool: OffscreenPool,
    surface: Offscreen,
    at: EditorArea,
    projection: CameraProjection | bpy.types.Object,
    consume: Callable[[gpu.types.GPUOffScreen, gpu.types.Buffer | None], Outcome[T]],
    *,
    readback: bool = False,
    **options: Unpack[ViewportOptions],
) -> Outcome[T]:
    """Renders a projection or evaluated camera and lends the native target and optional readback buffer."""
    window = at.window
    layer = options.get("view_layer")
    layer_scene = layer.id_data if layer is not None else None
    scene = options.get("scene") or (layer_scene if isinstance(layer_scene, bpy.types.Scene) else window.scene)
    layer = layer or (window.view_layer if window.scene == scene else scene.view_layers[0])
    render = scene.render
    shot = (
        Ok(projection)
        if isinstance(projection, CameraProjection)
        else evaluated_depsgraph(layer).bind(lambda graph: CameraProjection.of(projection, graph, size=(surface.width, surface.height), pixel_aspect=(render.pixel_aspect_x, render.pixel_aspect_y)))
    )

    def drawn(camera: CameraProjection, target: gpu.types.GPUOffScreen, data: gpu.types.Buffer | None) -> Outcome[T]:
        return camera.view.bind(
            lambda view: render_viewport(
                target,
                at,
                scene=scene,
                view_layer=layer,
                view=view,
                projection=camera.matrix,
                do_color_management=options.get("do_color_management", False),
                draw_background=options.get("draw_background", True),
                draw_overlays=options.get("draw_overlays", False),
            )
        ).bind(lambda _: consume(target, data))

    return shot.bind(lambda camera: pool.using(surface, lambda target, data: drawn(camera, target, data), readback=readback))


def viewport_texture[T](
    pool: OffscreenPool, surface: Offscreen, at: EditorArea, projection: CameraProjection | bpy.types.Object, consume: Callable[[gpu.types.GPUTexture], Outcome[T]], **options: Unpack[ViewportOptions]
) -> Outcome[T]:
    """Lends the viewport's resident color texture through the consumer's GPU work."""
    return viewport(pool, surface, at, projection, lambda target, _: consume(target.texture_color), **options)


def read_view3d(pool: OffscreenPool, surface: Offscreen, at: EditorArea, camera: bpy.types.Object, **options: Unpack[ViewportOptions]) -> Outcome[NDArray[numpy.float32]]:
    """Captures a camera view as owned, top-first RGBA."""

    def read(target: gpu.types.GPUOffScreen, data: gpu.types.Buffer | None) -> Outcome[NDArray[numpy.float32]]:
        with pixel_projection(target):
            return read_pixels(surface.bounds, data=data)

    return viewport(pool, surface, at, camera, read, readback=True, **options)


def viewport_camera(scene: bpy.types.Scene, space: bpy.types.SpaceView3D, /) -> Option[bpy.types.Object]:
    """Returns the local camera or scene camera used by the 3D View."""
    return option.of_optional(space.camera if space.use_local_camera else scene.camera).filter(lambda item: isinstance(item.data, bpy.types.Camera))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ViewportOptions", "camera_frame", "capture_projection", "read_view3d", "viewport", "viewport_camera", "viewport_texture"]
