"""Settings an add-on stores on the empty of a rig."""

from typing import Annotated

import bpy

from rasm.datablocks.rna.enums import enum_items
from rasm.lights.placement import RigAxes, RigFocus

# --- [TYPES] ----------------------------------------------------------------------------


class RigSetup(bpy.types.PropertyGroup):
    """Focus, axes, linking, and reference of one rig empty."""

    focus: Annotated[str, bpy.props.EnumProperty(name="Focus", description="Rig center", items=enum_items(RigFocus), default=RigFocus.BOUNDS)]
    bone: Annotated[str, bpy.props.StringProperty(name="Bone", description="Pose bone centering a bone focus")]
    axes: Annotated[str, bpy.props.EnumProperty(name="Axes", description="Azimuth and elevation axes", items=enum_items(RigAxes), default=RigAxes.CAMERA)]
    linked: Annotated[bool, bpy.props.BoolProperty(name="Target Alone", description="Lights reach target and descendants alone")]
    reference: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(type=bpy.types.Image, name="Reference", description="Image a matched rig reads")]
    size: Annotated[int, bpy.props.IntProperty(name="Reference Width", min=1, default=256)]
    height: Annotated[int, bpy.props.IntProperty(name="Reference Height", description="Height in pixels, zero uses the width", min=0)]


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RigSetup"]
