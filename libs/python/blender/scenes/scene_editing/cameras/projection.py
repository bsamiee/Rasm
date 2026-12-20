"""Copy evaluated linear camera transforms and project axial footprints."""

from functools import partial
import math
from typing import Literal, Self

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
from mathutils import Matrix, Vector
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.datablocks.evaluation.transforms import matrix_rows
from rasm.records.faults import Fault, joined, Outcome, Reason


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
                    partial(Fault.of, HostReason.REFUSED, camera, member="calc_matrix_camera")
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

        return projected.bind(lambda matrix: catch(posed, exception=RuntimeError)(matrix).map_error(partial(Fault.of, HostReason.REFUSED, camera))).map(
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
        return joined(
            lambda camera, scene: cls.for_scene(camera, scene, depsgraph, engine=engine),
            option.of_optional(engine.camera_override).to_result_with(partial(Fault.of, Reason.ABSENT, engine, member="camera_override")),
            option.of_optional(depsgraph.scene_eval).to_result_with(partial(Fault.of, Reason.ABSENT, depsgraph, member="scene_eval")),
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
        return catch(self.pose.inverted, exception=ValueError)().map_error(lambda error: Fault.of(HostReason.REFUSED, "camera pose", error))

    def footprint(self, depth: float, /) -> Outcome[tuple[Vector, ...]]:
        """Returns the world-space rectangle at axial depth, counterclockwise from the lower-left corner."""

        def projected(inverse: Matrix) -> tuple[Vector, ...]:
            near = (inverse @ Vector((x, y, -1.0, 1.0)) for x, y in ((-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)))
            pose = self.pose
            return tuple(pose @ Vector((corner.x * factor, corner.y * factor, -depth)) for corner in near for factor in (-depth / corner.z if self.kind == "PERSP" else 1.0 / corner.w,))

        return (
            Ok(depth)
            .filter(lambda value: math.isfinite(value) and value > 0.0, Fault.of(Reason.OUTSIDE, "Camera footprint", depth, member="positive camera depth"))
            .bind(lambda _: catch(self.matrix.inverted, exception=ValueError)().map_error(lambda error: Fault.of(HostReason.REFUSED, "camera projection", error)))
            .map(projected)
        )


__all__ = ["CameraProjection"]
