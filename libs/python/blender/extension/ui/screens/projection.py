"""Evaluated camera projection for viewport capture and framing."""

from math import isfinite
from typing import Literal

import bpy
from expression import Error, Ok
from expression.extra.result import catch
from mathutils import Matrix, Vector
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

from ...errors import HostReason

# --- [MODELS] ---------------------------------------------------------------------------


class CameraProjection(msgspec.Struct, frozen=True, kw_only=True):
    """Evaluated lens and pose retained independently of the scene and its dependency graph."""

    world_from_camera: tuple[tuple[float, ...], ...]
    clip_from_camera: tuple[tuple[float, ...], ...]
    kind: Literal["PERSP", "ORTHO"]

    @staticmethod
    def of(camera: bpy.types.Object, depsgraph: bpy.types.Depsgraph, /, *, size: tuple[int, int], pixel_aspect: tuple[float, float] = (1.0, 1.0)) -> Outcome["CameraProjection"]:
        """Resolves constraints, animation, sensor fit, shifts, and clipping against the given graph."""
        width, height = size
        scale_x, scale_y = pixel_aspect
        original = camera.original
        source = original if isinstance(original, bpy.types.Object) else camera
        match source.evaluated_get(depsgraph), min(size) > 0 and all(isfinite(value) and value > 0.0 for value in pixel_aspect):
            case bpy.types.Object(data=bpy.types.Camera(type=("PERSP" | "ORTHO") as kind)) as evaluated, True:

                def held(matrix: Matrix) -> CameraProjection:
                    return CameraProjection(world_from_camera=matrix_rows(evaluated.matrix_world.normalized()), clip_from_camera=matrix_rows(matrix), kind=kind)

                return (
                    catch(source.calc_matrix_camera, exception=RuntimeError)(depsgraph, x=width, y=height, scale_x=scale_x, scale_y=scale_y)
                    .map_error(lambda error: Fault.of(HostReason.REFUSED, camera, error, member="calc_matrix_camera"))
                    .map(held)
                )
            case bpy.types.Object(data=bpy.types.Camera(type="PERSP" | "ORTHO")), False:
                return Error(Fault.of(Reason.OUTSIDE, "Camera projection", (size, pixel_aspect), member="positive raster size and pixel aspect"))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, camera, member="perspective or orthographic camera"))

    @staticmethod
    def for_scene(camera: bpy.types.Object, scene: bpy.types.Scene, depsgraph: bpy.types.Depsgraph, /) -> Outcome["CameraProjection"]:
        """Resolves a projection at the scene's full render aspect, including non-square pixels."""
        render = scene.render
        return CameraProjection.of(camera, depsgraph, size=(render.resolution_x, render.resolution_y), pixel_aspect=(render.pixel_aspect_x, render.pixel_aspect_y))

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
        """World-to-camera transform, or an invalid pose fault."""
        return catch(self.pose.inverted, exception=ValueError)().map_error(lambda error: Fault.of(HostReason.REFUSED, "camera pose", error))

    def footprint(self, depth: float, /) -> Outcome[tuple[Vector, ...]]:
        """World-space rectangle at positive axial distance, from lower-left counterclockwise."""

        def projected(inverse: Matrix) -> tuple[Vector, ...]:
            near = (inverse @ Vector((x, y, -1.0, 1.0)) for x, y in ((-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)))
            pose = self.pose
            return tuple(pose @ Vector((corner.x * factor, corner.y * factor, -depth)) for corner in near for factor in (-depth / corner.z if self.kind == "PERSP" else 1.0 / corner.w,))

        return (
            Ok(depth)
            .filter(lambda value: isfinite(value) and value > 0.0, Fault.of(Reason.OUTSIDE, "Camera footprint", depth, member="positive camera depth"))
            .bind(lambda _: catch(self.matrix.inverted, exception=ValueError)().map_error(lambda error: Fault.of(HostReason.REFUSED, "camera projection", error)))
            .map(projected)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def matrix_rows(matrix: Matrix) -> tuple[tuple[float, ...], ...]:
    """Converts a 4x4 matrix into nested float tuples."""
    return tuple(row.to_tuple() for row in matrix[:])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CameraProjection", "matrix_rows"]
