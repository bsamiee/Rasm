"""Camera and 3D View projections that outlive the evaluated scene, and the pictures captured through them."""

from collections.abc import Callable, Iterable
from functools import partial
import math
from typing import Literal, Self, TypedDict, Unpack

import bpy
from bpy_extras.view3d_utils import location_3d_to_region_2d
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import gpu
from mathutils import Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.drawing.framebuffer import pixel_projection, read_pixels
from rasm.addons.drawing.offscreen import Offscreen, OffscreenPool, render_viewport
from rasm.addons.rectangles import Rect
from rasm.addons.screens.areas import EditorArea
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.rasters.frames import Rectangle
from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class CameraProjection(msgspec.Struct, frozen=True, kw_only=True):
    """Linear projection and pose that outlive the evaluated camera."""

    world_from_camera: tuple[tuple[float, ...], ...]
    clip_from_camera: tuple[tuple[float, ...], ...]
    kind: Literal["PERSP", "ORTHO"]

    @classmethod
    def from_matrices(cls, world_from_camera: Matrix, clip_from_camera: Matrix, /, *, perspective: bool) -> Self:
        """Copies camera or viewport matrices into a linear projection."""
        return cls(world_from_camera=_rows(world_from_camera), clip_from_camera=_rows(clip_from_camera), kind="PERSP" if perspective else "ORTHO")

    @classmethod
    def of(
        cls, camera: bpy.types.Object, depsgraph: bpy.types.Depsgraph, /, *, size: tuple[int, int], pixel_aspect: tuple[float, float] = (1.0, 1.0), engine: bpy.types.RenderEngine | None = None
    ) -> Outcome[Self]:
        """Resolves a linear camera for a raster, using the active eye when a render engine is supplied."""
        width, height = size
        scale_x, scale_y = pixel_aspect
        original = camera.original
        source = original if isinstance(original, bpy.types.Object) else camera
        evaluated = source.evaluated_get(depsgraph)
        match evaluated.data:
            case bpy.types.Camera() if engine is not None and engine.use_spherical_stereo(evaluated):
                return Error(Fault.of(Reason.OUTSIDE, camera, member="linear render-view projection"))
            case bpy.types.Camera(type=("PERSP" | "ORTHO") as kind) as lens if min(size) > 0 and all(math.isfinite(value) and value > 0.0 for value in pixel_aspect):
                projected = catch(source.calc_matrix_camera, exception=RuntimeError)(depsgraph, x=width, y=height, scale_x=scale_x, scale_y=scale_y).map_error(
                    partial(Fault.of, BlenderReason.REFUSED, camera, member="calc_matrix_camera")
                )
            case bpy.types.Camera(type="PERSP" | "ORTHO"):
                return Error(Fault.of(Reason.OUTSIDE, camera, (size, pixel_aspect), member="positive raster size and pixel aspect"))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, camera, member="perspective or orthographic camera"))

        def posed(matrix: Matrix) -> tuple[Matrix, Matrix]:
            if engine is None:
                return evaluated.matrix_world.normalized(), matrix
            shift = engine.camera_shift_x(evaluated) - lens.shift_x
            aspect = height * scale_y / (width * scale_x)
            view_factor = aspect if lens.sensor_fit == "VERTICAL" or (lens.sensor_fit == "AUTO" and aspect > 1.0) else 1.0
            matrix[0] -= (2.0 * shift * view_factor) * matrix[3]
            return engine.camera_model_matrix(evaluated), matrix

        return projected.bind(lambda matrix: catch(posed, exception=RuntimeError)(matrix).map_error(partial(Fault.of, BlenderReason.REFUSED, camera))).map(
            lambda matrices: cls.from_matrices(*matrices, perspective=kind == "PERSP")
        )

    @classmethod
    def for_scene(cls, camera: bpy.types.Object, scene: bpy.types.Scene, depsgraph: bpy.types.Depsgraph, /, *, engine: bpy.types.RenderEngine | None = None) -> Outcome[Self]:
        """Resolves the camera projection at the full render aspect."""
        render = scene.render
        return cls.of(camera, depsgraph, size=(render.resolution_x, render.resolution_y), pixel_aspect=(render.pixel_aspect_x, render.pixel_aspect_y), engine=engine)

    @classmethod
    def for_render(cls, depsgraph: bpy.types.Depsgraph, engine: bpy.types.RenderEngine, /) -> Outcome[Self]:
        """Resolves the full-frame projection of the render engine's active view."""
        return combined(
            option.of_optional(engine.camera_override).to_result_with(partial(Fault.of, Reason.ABSENT, engine, member="camera_override")),
            option.of_optional(depsgraph.scene_eval).to_result_with(partial(Fault.of, Reason.ABSENT, depsgraph, member="scene_eval")),
        ).bind(lambda camera, scene: cls.for_scene(camera, scene, depsgraph, engine=engine))

    @classmethod
    def for_view(cls, view: bpy.types.RegionView3D, /) -> Outcome[Self]:
        """Copies the active projection of a Blender viewport region."""
        return (
            catch(view.view_matrix.inverted, exception=ValueError)()
            .map_error(partial(Fault.of, BlenderReason.REFUSED, view, member="view_matrix"))
            .map(lambda pose: cls.from_matrices(pose, view.window_matrix, perspective=view.is_perspective))
        )

    @property
    def pose(self) -> Matrix:
        """Camera-to-world transform."""
        return Matrix(self.world_from_camera)

    @property
    def matrix(self) -> Matrix:
        """Camera-to-clip transform."""
        return Matrix(self.clip_from_camera)

    @property
    def view(self) -> Outcome[Matrix]:
        """World-to-camera transform."""
        return catch(self.pose.inverted, exception=ValueError)().map_error(lambda error: Fault.of(BlenderReason.REFUSED, "camera pose", error))

    def cropped(self, bounds: Rectangle, /) -> Self:
        """Fills the raster with the given normalized left, bottom, right, and top bounds."""
        left, bottom, right, top = bounds.left, bounds.bottom, bounds.right, bounds.top
        sx, sy = 1.0 / max(right - left, 1e-4), 1.0 / max(top - bottom, 1e-4)
        viewport = Matrix(((sx, 0.0, 0.0, sx * (1.0 - left - right)), (0.0, sy, 0.0, sy * (1.0 - bottom - top)), (0.0, 0.0, 1.0, 0.0), (0.0, 0.0, 0.0, 1.0)))
        return msgspec.structs.replace(self, clip_from_camera=_rows(viewport @ self.matrix))

    def project(self, position: Vector, /) -> Outcome[Vector]:
        """Returns normalized raster X and Y and signed axial depth for a world position."""

        def projected(view: Matrix, /) -> Outcome[Vector]:
            local = view @ position.to_3d()
            clip = self.matrix @ local.to_4d()
            return (
                Ok(clip.w)
                .filter_with(lambda w: w != 0.0, lambda _: Fault.of(Reason.OUTSIDE, position, member="camera projection plane"))
                .map(lambda w: Vector((0.5 * (clip.x / w + 1.0), 0.5 * (clip.y / w + 1.0), -local.z)))
            )

        return self.view.bind(projected)

    def _unprojected(self, samples: Iterable[tuple[float, float]], depth: float, /) -> Outcome[tuple[Vector, ...]]:
        def projected(inverse: Matrix, /) -> tuple[Vector, ...]:
            pose = self.pose
            plane = (inverse @ Vector((2.0 * x - 1.0, 2.0 * y - 1.0, -1.0, 1.0)) for x, y in samples)
            return tuple(pose @ Vector((point.x * scale, point.y * scale, -depth)) for point in plane for scale in (-depth / point.z if self.kind == "PERSP" else 1.0 / point.w,))

        return (
            Ok(depth)
            .filter_with(lambda value: math.isfinite(value) and value > 0.0, lambda _: Fault.of(Reason.OUTSIDE, depth, member="positive camera depth"))
            .bind(lambda _: catch(self.matrix.inverted, exception=ValueError)().map_error(partial(Fault.of, BlenderReason.REFUSED, self)))
            .bind(lambda inverse: catch(projected, exception=ZeroDivisionError)(inverse).map_error(partial(Fault.of, Reason.OUTSIDE, self)))
        )

    def unproject(self, sample: tuple[float, float], depth: float, /) -> Outcome[Vector]:
        """Returns the world point at axial depth for a normalized raster sample measured from the lower left."""
        return self._unprojected((sample,), depth).map(lambda points: points[0])

    def footprint(self, depth: float, /) -> Outcome[tuple[Vector, ...]]:
        """Returns the world-space raster rectangle at axial depth, counterclockwise from the lower-left corner."""
        return self._unprojected(((0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)), depth)


class ViewportOptions(TypedDict, total=False):
    """Scene and drawing choices of a viewport capture. Omitted choices use the window's scene and view layer, draw the background, and skip overlays and color management."""

    scene: bpy.types.Scene | None
    view_layer: bpy.types.ViewLayer | None
    do_color_management: bool
    draw_background: bool
    draw_overlays: bool


# --- [OPERATIONS] -----------------------------------------------------------------------


def _rows(matrix: Matrix, /) -> tuple[tuple[float, ...], ...]:
    return tuple(row.to_tuple() for row in matrix[:])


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

__all__ = ["CameraProjection", "ViewportOptions", "camera_frame", "capture_projection", "read_view3d", "viewport", "viewport_camera", "viewport_texture"]
