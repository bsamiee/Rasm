"""Native rig settings, world placement, and light emission."""

from enum import Enum
from typing import Annotated

import bpy
from bpy_extras.io_utils import axis_conversion
from expression import Error, Ok, option
from mathutils import Matrix, Vector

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
    scene: bpy.types.Scene, layer: bpy.types.ViewLayer, context: bpy.types.Context, target: bpy.types.Object, members: tuple[bpy.types.Object, ...], setup: RigSetup, /
) -> Outcome[tuple[Matrix, float]]:
    """Resolves rig center, orientation, and size from evaluated world bounds."""

    def centered(low: Vector, high: Vector, /) -> Outcome[Vector]:
        match RigFocus[setup.focus]:
            case RigFocus.ORIGIN:
                return Ok(target.matrix_world.translation.copy())
            case RigFocus.BONE:
                return (
                    option
                    .of_optional(target.pose)
                    .bind(lambda pose: option.of_optional(pose.bones.get(setup.bone)))
                    .map(lambda bone: target.matrix_world @ bone.head)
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

    def axes() -> Outcome[Matrix]:
        match RigAxes[setup.axes]:
            case RigAxes.CAMERA:
                return option.of_optional(scene.camera).map(lambda camera: camera.matrix_world.to_3x3().normalized()).to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member="camera"))
            case RigAxes.VIEW:
                return rooted(bpy.types.WindowManager, context).bind(lambda manager: AreaQuery(space=bpy.types.SpaceView3D).first(manager.windows)).bind(oriented)
            case RigAxes.TARGET:
                return Ok(target.matrix_world.to_3x3().normalized() @ axis_conversion(from_forward="-Z", from_up="Y"))
            case RigAxes.WORLD:
                return Ok(axis_conversion(from_forward="-Z", from_up="Y"))

    def bounded(low: Vector, high: Vector, /) -> Outcome[tuple[Matrix, float]]:
        def placed(center: Vector, orientation: Matrix, /) -> Outcome[tuple[Matrix, float]]:
            radius = Vector(tuple(max(abs(a), abs(b)) for a, b in zip((low - center)[:], (high - center)[:], strict=True))).length
            return converted_value(radius, Positive, f"{target!r}.bound_box {low[:]} to {high[:]}").map(lambda held: (Matrix.LocRotScale(center[:], orientation, None).freeze(), held))

        return joined(placed, centered(low, high), axes())

    def evaluated(depsgraph: bpy.types.Depsgraph, /) -> Outcome[tuple[Matrix, float]]:
        corners = bound_corners(members, depsgraph)
        match corners.size:
            case 0:
                return Error(Fault.of(Reason.ABSENT, target, member="bound_box"))
            case _:
                return bounded(Vector(corners.min(axis=0).tolist()), Vector(corners.max(axis=0).tolist()))

    return evaluated_depsgraph(layer).bind(evaluated)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RigSetup", "rig_frame"]
