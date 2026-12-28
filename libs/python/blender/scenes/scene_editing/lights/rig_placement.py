"""Native rig settings, world placement, and light emission."""

from enum import Enum
from typing import Annotated

import bpy
from bpy_extras.io_utils import axis_conversion
from expression import Error, Ok, option
from mathutils import Matrix, Quaternion, Vector
import numpy
from numpy.typing import NDArray

from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.evaluation.transforms import frame_delta
from rasm.datablocks.rna.enums import choices
from rasm.datablocks.rna.paths import rooted
from rasm.datablocks.rna.values import converted_value
from rasm.editors.screens.areas import AreaQuery, Located
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Positive
from rasm.scene_editing.objects.geometry import bound_corners

# --- [TYPES] ----------------------------------------------------------------------------


class RigFocus(Enum):
    """Rig center, valued by its label and description."""

    BOUNDS = ("Bounds", "Midpoint of evaluated bounds of target and descendants")
    ORIGIN = ("Origin", "Target origin")
    BONE = ("Bone", "Pose bone head of armature target")
    CURSOR = ("3D Cursor", "3D cursor location")


class RigAxes(Enum):
    """Azimuth and elevation axes, valued by its label and description."""

    CAMERA = ("Camera", "Scene camera axes")
    VIEW = ("View", "3D view axes")
    TARGET = ("Target", "Target object axes")
    WORLD = ("World", "World +X right, +Z up, and -Y back")


class RigSetup(bpy.types.PropertyGroup):
    """Focus, axes, linking, and reference of one rig empty."""

    focus: Annotated[str, bpy.props.EnumProperty(name="Focus", description="Rig center", items=choices((focus.name, *focus.value) for focus in RigFocus), default=RigFocus.BOUNDS.name)]
    bone: Annotated[str, bpy.props.StringProperty(name="Bone", description="Pose bone centering a bone focus")]
    axes: Annotated[str, bpy.props.EnumProperty(name="Axes", description="Azimuth and elevation axes", items=choices((axes.name, *axes.value) for axes in RigAxes), default=RigAxes.CAMERA.name)]
    linked: Annotated[bool, bpy.props.BoolProperty(name="Target Alone", description="Lights reach target and descendants alone")]
    reference: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(type=bpy.types.Image, name="Reference", description="Image a matched rig reads")]
    size: Annotated[int, bpy.props.IntProperty(name="Reference Width", min=1, default=256)]
    height: Annotated[int, bpy.props.IntProperty(name="Reference Height", description="Height in pixels, zero uses the width", min=0)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def rig_frame(
    scene: bpy.types.Scene,
    layer: bpy.types.ViewLayer,
    context: bpy.types.Context,
    target: bpy.types.Object,
    members: tuple[bpy.types.Object, ...],
    setup: RigSetup,
    /,
    *,
    view: Quaternion | None = None,
) -> Outcome[tuple[Matrix, float]]:
    """Resolves center and size from evaluated bounds with optional caller-supplied viewport orientation."""
    focus, reference = RigFocus[setup.focus], RigAxes[setup.axes]

    def centered(bounds: NDArray[numpy.float64], evaluated: bpy.types.Object, world: Matrix, /) -> Outcome[Vector]:
        match focus:
            case RigFocus.ORIGIN:
                return Ok(world.to_translation())
            case RigFocus.BONE:
                return (
                    option
                    .of_optional(evaluated.pose)
                    .bind(lambda pose: option.of_optional(pose.bones.get(setup.bone)))
                    .map(lambda bone: world @ bone.head)
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, target, member=setup.bone))
                )
            case RigFocus.CURSOR:
                return Ok(scene.cursor.location.copy())
            case RigFocus.BOUNDS:
                return Ok(Vector(bounds.mean(axis=0).tolist()))

    def oriented(found: Located, /) -> Outcome[Matrix]:
        match found.area.spaces.active:
            case bpy.types.SpaceView3D(region_3d=bpy.types.RegionView3D(view_rotation=rotation)):
                return Ok(rotation.to_matrix())
            case space:
                return Error(Fault.of(Reason.OUTSIDE, f"{found.area!r}.spaces.active.region_3d", type(space).__name__, member=bpy.types.SpaceView3D))

    def axes(world: Matrix, depsgraph: bpy.types.Depsgraph, /) -> Outcome[Matrix]:
        match reference:
            case RigAxes.CAMERA:
                return (
                    option
                    .of_optional(scene.camera)
                    .map(lambda camera: camera.evaluated_get(depsgraph).matrix_world.to_quaternion().to_matrix())
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member="camera"))
                )
            case RigAxes.VIEW:
                region = context.region_data if context.view_layer == layer else None
                invoking = region.view_rotation if isinstance(region, bpy.types.RegionView3D) else None
                return (
                    option
                    .of_optional(view or invoking)
                    .map(lambda rotation: Ok(rotation.to_matrix()))
                    .default_with(
                        lambda: (
                            rooted(bpy.types.WindowManager, context)
                            .bind(lambda manager: AreaQuery(space=bpy.types.SpaceView3D).first(window for window in manager.windows if window.view_layer == layer))
                            .bind(oriented)
                        )
                    )
                )
            case RigAxes.TARGET | RigAxes.WORLD:
                return frame_delta(axis_conversion(to_forward="-Z", to_up="Y"), world.to_quaternion().to_matrix() if reference is RigAxes.TARGET else Matrix.Identity(3))

    def ready(depsgraph: bpy.types.Depsgraph, /) -> Outcome[tuple[Matrix, float]]:
        corners = bound_corners(members, depsgraph)
        if not corners.size:
            return Error(Fault.of(Reason.ABSENT, target, member="bound_box"))
        bounds = numpy.stack((corners.min(axis=0), corners.max(axis=0)))
        evaluated = target.evaluated_get(depsgraph)
        world = evaluated.matrix_world.copy()

        def placed(center: Vector, orientation: Matrix, /) -> Outcome[tuple[Matrix, float]]:
            radius = float(numpy.linalg.norm(numpy.abs(bounds - center[:]).max(axis=0)))
            return converted_value(radius, Positive, f"{target!r}.bound_box {bounds.tolist()}").map(lambda held: (Matrix.LocRotScale(center[:], orientation, None).freeze(), held))

        return combined(centered(bounds, evaluated, world), axes(world, depsgraph)).bind(placed)

    return evaluated_depsgraph(layer).bind(ready)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RigAxes", "RigFocus", "RigSetup", "rig_frame"]
