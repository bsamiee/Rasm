"""Cameras of a render and of a 3D View as projections that outlive the evaluated scene."""

from collections.abc import Iterable
from functools import partial
import math
from typing import Literal, Self

import bpy
from bpy_extras.view3d_utils import location_3d_to_region_2d
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
from mathutils import Matrix, Vector
import msgspec

from rasm.addons.rectangles import Rect
from rasm.datablocks.errors import BlenderReason
from rasm.rasters.frames import Rectangle
from rasm.records.faults import Fault, Outcome, Reason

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
        cls,
        camera: bpy.types.Object,
        depsgraph: bpy.types.Depsgraph,
        /,
        *,
        size: tuple[int, int] | None = None,
        pixel_aspect: tuple[float, float] | None = None,
        engine: bpy.types.RenderEngine | None = None,
    ) -> Outcome[Self]:
        """Resolves a linear camera for a raster, the scene's own while its size and pixel aspect are left out, through the active eye when a render engine is given."""
        scene = depsgraph.scene
        if scene is None:
            return Error(Fault.of(Reason.ABSENT, depsgraph, member="scene"))
        render, original = scene.render, camera.original
        width, height = size or (render.resolution_x, render.resolution_y)
        scale_x, scale_y = pixel_aspect or (render.pixel_aspect_x, render.pixel_aspect_y)
        source = original if isinstance(original, bpy.types.Object) else camera
        evaluated = source.evaluated_get(depsgraph)
        match evaluated.data:
            case bpy.types.Camera() if engine is not None and engine.use_spherical_stereo(evaluated):
                return Error(Fault.of(Reason.OUTSIDE, camera, member="linear render-view projection"))
            case bpy.types.Camera(type=("PERSP" | "ORTHO") as kind) as lens if min(width, height) > 0 and all(math.isfinite(value) and value > 0.0 for value in (scale_x, scale_y)):
                projected = catch(source.calc_matrix_camera, exception=RuntimeError)(depsgraph, x=width, y=height, scale_x=scale_x, scale_y=scale_y)
            case bpy.types.Camera(type="PERSP" | "ORTHO"):
                return Error(Fault.of(Reason.OUTSIDE, camera, (width, height, scale_x, scale_y), member="positive raster size and pixel aspect"))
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

        return (
            projected
            .bind(catch(posed, exception=RuntimeError))
            .map_error(partial(Fault.of, BlenderReason.REFUSED, camera, member="calc_matrix_camera"))
            .map(lambda matrices: cls.from_matrices(*matrices, perspective=kind == "PERSP"))
        )

    @classmethod
    def for_render(cls, engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph, /) -> Outcome[Self]:
        """Resolves the full frame of the view a render engine is rendering."""
        camera = option.of_optional(engine.camera_override).to_result_with(partial(Fault.of, Reason.ABSENT, engine, member="camera_override"))
        return camera.bind(lambda held: cls.of(held, depsgraph, engine=engine))

    @classmethod
    def for_viewport(cls, space: bpy.types.SpaceView3D, view: bpy.types.RegionView3D, depsgraph: bpy.types.Depsgraph, size: tuple[int, int], /, *, region: Rectangle | None = None) -> Outcome[Self]:
        """Projects the camera's frame a 3D View looks through, or its own view, at a raster's size, with a part of that filling the raster when one is given."""

        def live() -> Outcome[Self]:
            pose = catch(view.view_matrix.inverted, exception=ValueError)().map_error(partial(Fault.of, BlenderReason.REFUSED, view, member="view_matrix"))
            return pose.map(lambda held: cls.from_matrices(held, view.window_matrix, perspective=view.is_perspective))

        camera = option.of_optional(depsgraph.scene).bind(lambda scene: viewport_camera(scene, space)) if view.view_perspective == "CAMERA" else NOTHING
        shot = camera.map(lambda held: cls.of(held, depsgraph, size=size)).default_with(live)
        return shot if region is None or region == Rectangle() else shot.map(lambda held: held.cropped(region))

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

    def unproject(self, samples: Iterable[tuple[float, float]], depth: float, /) -> Outcome[tuple[Vector, ...]]:
        """Returns the world point at axial depth for each normalized raster sample, measured from the lower left."""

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

    def footprint(self, depth: float, /) -> Outcome[tuple[Vector, ...]]:
        """Returns the world-space raster rectangle at axial depth, counterclockwise from the lower-left corner."""
        return self.unproject(((0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)), depth)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _rows(matrix: Matrix, /) -> tuple[tuple[float, ...], ...]:
    return tuple(row.to_tuple() for row in matrix[:])


def viewport_camera(scene: bpy.types.Scene, space: bpy.types.SpaceView3D, /) -> Option[bpy.types.Object]:
    """Returns the local camera or scene camera used by the 3D View."""
    return option.of_optional(space.camera if space.use_local_camera else scene.camera).filter(lambda item: isinstance(item.data, bpy.types.Camera))


def camera_frame(scene: bpy.types.Scene, region: bpy.types.Region, view: bpy.types.RegionView3D, camera: bpy.types.Object, bounds: Rect, /) -> Option[Rect]:
    """Returns where a 3D View region shows a camera's frame, cut to the bounds, in region pixels. An evaluated camera gives its place at this frame."""
    match camera.data:
        case bpy.types.Camera() as lens:
            pose, frame = camera.matrix_world.normalized(), lens.view_frame(scene=scene)
            corners = tuple(point for corner in frame if isinstance(point := location_3d_to_region_2d(region, view, pose @ corner), Vector))
            shown = Some(corners).filter(lambda points: len(points) == len(frame)).map(lambda points: Rect.bounding((point.x, point.y) for point in points).intersection(bounds))
            return shown.filter(lambda rect: min(rect.width, rect.height) > 0.0)
        case _:
            return NOTHING


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CameraProjection", "camera_frame", "viewport_camera"]
