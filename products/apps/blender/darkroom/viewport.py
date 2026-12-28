"""Two drawn styles of a 3D View and the camera command, beside Blender's own viewport controls."""

from collections.abc import Mapping
from contextlib import nullcontext
from enum import Enum
from functools import partial
from types import MappingProxyType
from typing import Annotated, Final

from bl_ui.space_view3d import VIEW3D_PT_shading, VIEW3D_PT_view3d_properties
import bpy
from expression import Error, Ok, Option

from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.menus import Append
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.screens.areas import AreaRef, EditorArea
from rasm.addons.screens.arrangements import EditorState
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.records.faults import Fault, Outcome, present, Reason
from rasm.review.viewport import viewport_camera

# --- [VALUES] ---------------------------------------------------------------------------

_STYLES: Final = Resource[dict[AreaRef, EditorState]](made=lambda _addon: nullcontext({}), renewed=lambda _: {})

# --- [TYPES] ----------------------------------------------------------------------------


class Style(Enum):
    """Shading of one viewport that Blender has no button for, and the return to what it had."""

    CLAY = MappingProxyType({
        "type": "SOLID",
        "light": "STUDIO",
        "color_type": "SINGLE",
        "single_color": (0.68, 0.66, 0.61),
        "show_shadows": True,
        "show_cavity": True,
        "cavity_type": "BOTH",
        "show_object_outline": False,
        "background_type": "THEME",
    })
    BLUEPRINT = MappingProxyType({
        "type": "SOLID",
        "light": "FLAT",
        "color_type": "SINGLE",
        "single_color": (0.055, 0.15, 0.29),
        "show_shadows": False,
        "show_cavity": True,
        "cavity_type": "SCREEN",
        "curvature_ridge_factor": 1.8,
        "curvature_valley_factor": 0.45,
        "show_object_outline": True,
        "object_outline_color": (0.63, 0.8, 0.94),
        "background_type": "VIEWPORT",
        "background_color": (0.03, 0.075, 0.16),
    })
    PREVIOUS = MappingProxyType({})

    def __init__(self, shading: Mapping[str, Value]) -> None:
        """Addresses each shading setting from the 3D View."""
        self.settings = {f"shading.{member}": value for member, value in shading.items()}


class Styled(bpy.types.PropertyGroup):
    """A viewport style applied to the active 3D editor."""

    style: Annotated[str, bpy.props.EnumProperty(name="Viewport Style", description="Change only the active viewport's display", items=enum_items(Style))]


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Styled, icon="SHADING_SOLID", options=frozenset())
def set_view_style(call: Call[Styled]) -> Outcome[OperatorResult]:
    """Draw this viewport as clay or a blueprint, or as it was before."""
    if not isinstance(call.context.space_data, bpy.types.SpaceView3D):
        return Error(Fault.of(Reason.UNMET, "Viewport Style", member="3D View"))
    history = _STYLES[call.addon]

    def applied(at: EditorArea, key: AreaRef) -> Outcome[OperatorResult]:
        style = EditorState(root=bpy.types.SpaceView3D, values=Style[call.properties.style].settings)

        def shown(prior: Option[EditorState]) -> OperatorResult:
            history.update((key, held) for held in prior.to_list() if style.values)
            at.area.tag_redraw()
            return Finished()

        if not style.values and key not in history:
            return Ok(Cancelled(reason="This viewport has no earlier style"))
        return history.pop(key, EditorState()).applied(at).bind(lambda _: style.applied(at)).map(shown)

    return EditorArea.current(call.context).bind(lambda at: present(at.area, "viewport", at.ref).bind(partial(applied, at)))


@Operator.of(icon="CAMERA_DATA")
def render_from_viewport_camera(call: Call) -> Outcome[OperatorResult]:
    """Set the active viewport camera as the scene's default camera."""
    match call.context.scene, call.context.space_data:
        case bpy.types.Scene() as scene, bpy.types.SpaceView3D() as space:
            return (
                viewport_camera(scene, space)
                .to_result_with(lambda: Fault.of(Reason.UNMET, scene.name, member="camera in this viewport"))
                .bind(lambda camera: write(scene, {"camera": camera}))
                .map(lambda prior: Finished() if prior else Cancelled(reason="The viewport already uses the scene camera"))
            )
        case _:
            return Error(Fault.of(Reason.UNMET, "Render Camera", member="3D View and scene"))


# --- [COMPOSITION] ----------------------------------------------------------------------

declarations: Final = (
    Append(target=VIEW3D_PT_shading, items=(Layout.grid(Button(set_view_style, enum="style"), columns=2, align=True, prerequisites=(_STYLES,)),)),
    Append(
        target=VIEW3D_PT_view3d_properties,
        items=(Button(render_from_viewport_camera, text="Use as Scene Camera"),),
        condition=Equals(descriptor=Descriptor.of(bpy.types.SpaceView3D, "use_local_camera", bpy.types.BoolProperty)),
    ),
)
