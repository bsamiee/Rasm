"""Native camera and viewport presentation controls."""

from collections.abc import Mapping
from contextlib import nullcontext
from enum import Enum
from functools import partial
from types import MappingProxyType
from typing import Annotated, Final

import bpy
from expression import Error, Ok, Some

from rasm.blender.commands.native import dotted
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import Resource
from rasm.blender.data.rna.descriptors import Value, written
from rasm.blender.data.rna.enums import enum_choices
from rasm.blender.data.rna.paths import RnaPath, Struct
from rasm.blender.scene.cameras import viewport_camera
from rasm.blender.ui.layout.rows import FUNCTIONS, Layout, OperatorButton
from rasm.blender.ui.screens.areas import AreaRef, EditorState, Located
from rasm.records.faults import Fault, Outcome, Reason


class Style(Enum):
    """Viewport-only Workbench recipes."""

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
    WIREFRAME = MappingProxyType({"type": "WIREFRAME", "wireframe_color_type": "THEME"})
    MATERIAL = MappingProxyType({"type": "MATERIAL"})
    PREVIOUS = MappingProxyType({})

    @property
    def settings(self) -> Mapping[RnaPath, Value]:
        """RNA writes applied to one viewport's shading."""
        return {("shading", member): value for member, value in self.value.items()}


class Styled(bpy.types.PropertyGroup):
    """A viewport style applied to the active 3D editor."""

    style: Annotated[str, bpy.props.EnumProperty(name="Viewport Style", description="Change only the active viewport's display", items=enum_choices(Style))]


_STYLES: Final = Resource[dict[AreaRef, EditorState]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _: {}))


@Operator.of(Styled, icon=Some("SHADING_SOLID"), options=frozenset())
def set_view_style(call: Call[Styled]) -> Outcome[Answer]:
    """Change the active viewport's style and retain its prior settings for restoration."""
    match call.context.space_data:
        case bpy.types.SpaceView3D():
            choice = Style[call.properties.style]
        case _:
            return Error(Fault.of(Reason.UNMET, "Viewport Style", member="3D View"))

    def applied(at: Located, key: AreaRef, settings: EditorState) -> Outcome[Answer]:
        history = _STYLES[call.identity]
        original = dict(history.get(key, EditorState()).values)
        target = EditorState(values=tuple((original | dict(settings.values)).items()))

        def remembered(prior: EditorState) -> Answer:
            match choice:
                case Style.PREVIOUS:
                    history.pop(key, None)
                case _:
                    history[key] = EditorState(values=tuple((dict(prior.values) | original).items()))
            at.area.tag_redraw()
            return Done() if prior.values else Unchanged(reason="Viewport style already matches")

        return target.applied(at).map(lambda held: held.map(remembered).default_value(Unchanged(reason="3D View no longer available")))

    return Located.current(call.context).bind(
        lambda at: at.ref.to_result_with(lambda: Fault.of(Reason.ABSENT, at.area, member="viewport")).bind(
            lambda key: EditorState.of(bpy.types.SpaceView3D, choice.settings).bind(partial(applied, at, key))
        )
    )


@Operator.of(Empty, icon=Some("CAMERA_DATA"))
def render_from_viewport_camera(call: Call[Empty]) -> Outcome[Answer]:
    """Set the active viewport camera as the scene's default camera."""
    match call.context.scene, call.context.space_data:
        case bpy.types.Scene() as scene, bpy.types.SpaceView3D() as space:
            return (
                viewport_camera(scene, space)
                .to_result_with(lambda: Fault.of(Reason.UNMET, scene.name, member="camera in this viewport"))
                .bind(lambda camera: written(scene, ("camera",), camera))
                .map(lambda prior: Done() if prior.is_some() else Unchanged(reason="The viewport already uses the scene camera"))
            )
        case _:
            return Error(Fault.of(Reason.UNMET, "Render Camera", member="3D View and scene"))


def _camera_controls(identity: Identity, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
    match context.scene, context.space_data:
        case bpy.types.Scene() as scene, bpy.types.SpaceView3D() as space:
            owner, title = (space, "Viewport Camera") if space.use_local_camera else (scene, "Scene Camera")
        case _:
            return

    layout.prop(space, "use_local_camera", text="Local Camera")
    layout.prop(owner, "camera", text=title)
    layout.operator_context = "EXEC_REGION_WIN"
    actions = layout.row(align=True)
    actions.operator(dotted(bpy.ops.view3d.view_camera), text="Camera View", icon="CAMERA_DATA")
    actions.operator(dotted(bpy.ops.view3d.camera_to_view), text="", icon="CON_CAMERASOLVER")
    camera_object = owner.camera
    if camera_object is None or not isinstance(camera := camera_object.data, bpy.types.Camera):
        return
    if owner is space and camera_object != scene.camera:
        layout.operator(identity.name(bpy.types.Operator, render_from_viewport_camera.key), text="Use as Scene Camera", icon="RENDER_STILL")
    layout.prop(camera, "type", text="Projection")
    match camera.type:
        case "PERSP":
            layout.prop(camera, "angle" if camera.lens_unit == "FOV" else "lens")
            layout.prop(camera, "lens_unit")
        case "ORTHO":
            layout.prop(camera, "ortho_scale")
        case "PANO":
            layout.prop(camera, "panorama_type")
        case "CUSTOM":
            layout.prop(camera, "custom_mode", expand=True)
            shader = layout.row(align=True)
            shader.prop(camera, "custom_filepath" if camera.custom_mode == "EXTERNAL" else "custom_shader", text="")
            shader.context_pointer_set("object", camera_object)
            shader.operator(dotted(bpy.ops.object.camera_custom_update), text="", icon="FILE_REFRESH")


def _styles(layout: bpy.types.UILayout) -> bpy.types.UILayout:
    return layout.grid_flow(row_major=True, columns=2, even_columns=True, align=True)


styles: Final = Layout(rows=(OperatorButton(target=set_view_style, function=FUNCTIONS["operator_enum"], keywords={"property": "style"}),), container=Some(_styles), prerequisites=(_STYLES,))
camera_controls: Final = Layout(builder=Some(lambda identity: Ok((partial(_camera_controls, identity),))), prerequisites=(render_from_viewport_camera,))


__all__ = ["camera_controls", "styles"]
