"""Native rig settings, world placement, and light emission."""

from enum import Enum
from typing import Annotated

import bpy
from bpy_extras.io_utils import axis_conversion
from expression import Error, Ok, option
from mathutils import Matrix, Quaternion, Vector

from rasm.records.faults import Fault, joined, Outcome, Reason
from rasm.records.fields import Positive

from ...data.ids.evaluation import evaluated_depsgraph
from ...data.rna.descriptors import converted_value
from ...data.rna.enums import choices
from ...data.rna.paths import rooted
from ...ui.screens.areas import AreaQuery, Located
from ..objects import bound_corners

# --- [MODELS] ---------------------------------------------------------------------------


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
    size: Annotated[int, bpy.props.IntProperty(name="Reference Size", description="Side of the rendered reference image", min=1, default=256)]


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

    def centered(low: Vector, high: Vector, evaluated: bpy.types.Object, /) -> Outcome[Vector]:
        match RigFocus[setup.focus]:
            case RigFocus.ORIGIN:
                return Ok(evaluated.matrix_world.translation.copy())
            case RigFocus.BONE:
                return (
                    option
                    .of_optional(evaluated.pose)
                    .bind(lambda pose: option.of_optional(pose.bones.get(setup.bone)))
                    .map(lambda bone: evaluated.matrix_world @ bone.head)
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, target, member=setup.bone))
                )
            case RigFocus.CURSOR:
                return Ok(scene.cursor.location.copy())
            case RigFocus.BOUNDS:
                return Ok((low + high) / 2.0)

    def oriented(found: Located, /) -> Outcome[Matrix]:
        match found.area.spaces.active:
            case bpy.types.SpaceView3D(region_3d=bpy.types.RegionView3D(view_rotation=rotation)):
                return Ok(rotation.to_matrix())
            case space:
                return Error(Fault.of(Reason.OUTSIDE, f"{found.area!r}.spaces.active.region_3d", type(space).__name__, member=bpy.types.SpaceView3D))

    def axes(evaluated: bpy.types.Object, depsgraph: bpy.types.Depsgraph, /) -> Outcome[Matrix]:
        match RigAxes[setup.axes]:
            case RigAxes.CAMERA:
                return (
                    option
                    .of_optional(scene.camera)
                    .map(lambda camera: camera.evaluated_get(depsgraph).matrix_world.to_quaternion().to_matrix())
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member="camera"))
                )
            case RigAxes.VIEW if view is not None:
                return Ok(view.to_matrix())
            case RigAxes.VIEW if context.view_layer == layer and isinstance(context.region_data, bpy.types.RegionView3D):
                return Ok(context.region_data.view_rotation.to_matrix())
            case RigAxes.VIEW:
                return (
                    rooted(bpy.types.WindowManager, context)
                    .bind(lambda manager: AreaQuery(space=bpy.types.SpaceView3D).first(window for window in manager.windows if window.view_layer == layer))
                    .bind(oriented)
                )
            case RigAxes.TARGET:
                return Ok(evaluated.matrix_world.to_quaternion().to_matrix() @ axis_conversion(from_forward="-Z", from_up="Y"))
            case RigAxes.WORLD:
                return Ok(axis_conversion(from_forward="-Z", from_up="Y"))

    def placed(low: Vector, high: Vector, center: Vector, orientation: Matrix, /) -> Outcome[tuple[Matrix, float]]:
        radius = Vector(tuple(max(abs(a), abs(b)) for a, b in zip((low - center)[:], (high - center)[:], strict=True))).length
        return converted_value(radius, Positive, f"{target!r}.bound_box {low[:]} to {high[:]}").map(lambda held: (Matrix.LocRotScale(center[:], orientation, None).freeze(), held))

    def ready(depsgraph: bpy.types.Depsgraph, /) -> Outcome[tuple[Matrix, float]]:
        corners = bound_corners(members, depsgraph)
        match corners.size:
            case 0:
                return Error(Fault.of(Reason.ABSENT, target, member="bound_box"))
            case _:
                low, high = (Vector(extent(axis=0).tolist()) for extent in (corners.min, corners.max))
                evaluated = target.evaluated_get(depsgraph)
                return joined(lambda center, orientation: placed(low, high, center, orientation), centered(low, high, evaluated), axes(evaluated, depsgraph))

    return evaluated_depsgraph(layer).bind(ready)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RigSetup", "rig_frame"]
