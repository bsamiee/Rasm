"""Copy evaluated linear camera transforms and project axial footprints."""

from collections.abc import Iterable
from functools import partial
import math
from typing import Literal, Self

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
from mathutils import Matrix, Vector
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.transforms import matrix_rows
from rasm.rasters.geometry.frames import Rectangle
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
        return cls(world_from_camera=matrix_rows(world_from_camera), clip_from_camera=matrix_rows(clip_from_camera), kind="PERSP" if perspective else "ORTHO")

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
        return msgspec.structs.replace(self, clip_from_camera=matrix_rows(viewport @ self.matrix))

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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CameraProjection"]
