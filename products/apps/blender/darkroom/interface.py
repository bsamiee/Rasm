"""Darkroom's picture, cameras, compositor and delivery in the Blender editors."""

from functools import partial
from typing import Final, override

from bl_ui.space_image import IMAGE_HT_header
from bl_ui.space_node import NODE_HT_header
from bl_ui.space_view3d import VIEW3D_HT_header
import bpy
from expression import Error, NOTHING, Ok, Option, Some

from rasm.blender.commands import Answer, Call, Chord, Done, Empty, Keymap, Operator, Placement, PopupKind, PopupTarget
from rasm.blender.data import conditions, Descriptor, Identity, rooted, Setting, Struct, written
from rasm.blender.render import camera_border, FrameSize, selection_border
from rasm.blender.ui import aligned, Append, Arrangement, EditorState, Layout, Located, Opens, OperatorButton, Panel, PanelCopy, RESULT, Section, Sidebar
from rasm.records import Fault, Outcome, Reason

from .catalog import chain, entry_editor, stacks, tiles
from .render.renders import delivery, production, render_picture
from .review.metering import meter
from .review.proof import proof, proof_revision
from .review.results import history, scopes
from .views import camera_controls, styles

_CATEGORY: Final = "Darkroom"
_VIEW: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceView3D, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("VIEW_3D",))
_IMAGE: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("IMAGE_EDITOR",))
_COMPOSITOR: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, prop=bpy.types.SpaceNodeEditor.bl_rna.properties["tree_type"]), accepted=("CompositorNodeTree",))


class _ModelAvailable(conditions.Condition, frozen=True, kw_only=True):
    @override
    def holds(self, context: bpy.types.Context, item: Option[Struct] = NOTHING) -> bool:
        return context.area is not None and any(space.type == "VIEW_3D" for space in context.area.spaces)

    @property
    @override
    def message(self) -> str:
        return "this area holds a 3D View"


_MODEL: Final = _IMAGE & _ModelAvailable()


def _reveal(identity: Identity, at: Located) -> Outcome[Answer]:
    match at.area.spaces.active:
        case bpy.types.SpaceView3D() | bpy.types.SpaceImageEditor() | bpy.types.SpaceNodeEditor() as space:
            space.show_region_ui = True
            return (
                EditorState
                .of(bpy.types.Region, {("active_panel_category",): _CATEGORY}, Some("UI"))
                .bind(lambda state: identity.scheduler.queued(Arrangement(at=at, steps=(state,))))
                .map(lambda _: Done())
            )
        case _:
            return Error(Fault.of(Reason.UNMET, _CATEGORY, member="3D View, Image Editor, or Compositor"))


@Operator.of(Empty, condition=Some(_VIEW | _IMAGE | _COMPOSITOR), icon=Some("IMAGE_DATA"), options=frozenset())
def show_darkroom(call: Call[Empty]) -> Outcome[Answer]:
    """Open Darkroom's sidebar tab in the current editor."""
    return Located.current(call.context).bind(partial(_reveal, call.identity))


@Operator.of(Empty, condition=Some(_VIEW), icon=Some("IMAGE_DATA"), options=frozenset())
def review_render(call: Call[Empty]) -> Outcome[Answer]:
    """Review Render Result in this editor and keep its 3D view available."""

    def shown(at: Located) -> Outcome[Answer]:
        match call.context.scene:
            case bpy.types.Scene(render_image=bpy.types.Image(type="RENDER_RESULT") as result):
                area = at.area
                prior = area.ui_type

                def fitted(_: object) -> Outcome[Answer]:
                    match area.spaces.active:
                        case bpy.types.SpaceImageEditor() as editor:
                            return written(editor, ("image",), result).bind(lambda _: _reveal(call.identity, at))
                        case _:
                            return Error(Fault.of(Reason.UNMET, area, member="Image Editor"))

                return written(area, ("type",), "IMAGE_EDITOR").bind(fitted).or_else_with(lambda faults: written(area, ("ui_type",), prior).bind(lambda _: Error(faults)))
            case _:
                return Error(Fault.of(Reason.ABSENT, "Render Result", member="render a picture first"))

    return Located.current(call.context).bind(shown)


@Operator.of(Empty, condition=Some(_MODEL), icon=Some("VIEW3D"), options=frozenset())
def return_to_model(call: Call[Empty]) -> Outcome[Answer]:
    """Restore the 3D editor in this area."""
    return rooted(bpy.types.Area, call.context).bind(lambda area: written(area, ("type",), "VIEW_3D")).map(lambda _: Done())


_EFFECT_MENU: Final = PopupTarget(chain.menu.key, PopupKind.MENU)


def _effect_stack(layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
    match context.scene:
        case bpy.types.Scene() as scene:
            layout.prop(scene.render, "use_compositing", text="Composite Render")
            layout.template_scene_compositor_effects()
        case _:
            pass


def _picture_state(identity: Identity, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
    match context.scene:
        case bpy.types.Scene() if bpy.app.is_job_running("RENDER"):
            layout.label(text="Rendering", icon="TIME")
        case bpy.types.Scene(camera=None):
            layout.label(text="Choose a camera in Views", icon="CAMERA_DATA")
        case bpy.types.Scene() as scene if not tiles.has_proxy(identity, scene):
            layout.label(text="Render a picture to compare looks", icon="IMAGE_DATA")
        case _:
            pass


def _framing(identity: Identity, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
    match context.scene, FrameSize().bound(identity):
        case bpy.types.Scene() as scene, Ok(framed):
            width, height = framed.read(scene).pixels()
            layout.label(text=f"{width} x {height} px", translate=False)
            layout.prop(scene.render, "resolution_percentage", text="Scale", slider=True)
            line = layout.row(align=True)
            line.prop(scene.render, "resolution_x", text="Width")
            line.prop(scene.render, "resolution_y", text="Height")
            layout.prop(scene.render, "use_border", text="Render Region")
            if scene.render.use_border:
                layout.prop(scene.render, "use_crop_to_border", text="Crop to Region")
        case _:
            pass


def _proof_control(identity: Identity, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
    row = layout.row()
    row.enabled = proof_revision(identity, context).is_some()
    row.operator_context = "INVOKE_REGION_WIN"
    row.operator(identity.name(bpy.types.Operator, proof.opening.key), text="Compare Looks", icon="ARROW_LEFTRIGHT")


_OPEN: Final = OperatorButton(target=show_darkroom, keywords={"text": _CATEGORY})
_SHOW: Final[Chord] = {"type": "D", "alt": 1, "shift": 1}
_FIND: Final[Chord] = {"type": "K", "alt": 1, "shift": 1}
_REVIEW: Final[Chord] = {"type": "R", "alt": 1, "shift": 1}

rows: Final = (
    Panel(
        section=Section(
            key="editor_workflow",
            title=Some(_CATEGORY),
            opened=True,
            split=False,
            rows=(
                Section(
                    key="picture",
                    opened=True,
                    rows=(
                        Layout(builder=Some(lambda identity: Ok((partial(_picture_state, identity),)))),
                        Layout(rows=(render_picture, Layout(rows=(OperatorButton(target=review_render, keywords={"text": "Review"}),), visible=Some(_VIEW))), container=Some(aligned)),
                        Layout(rows=(OperatorButton(target=return_to_model),), visible=Some(_MODEL)),
                        Layout(rows=(scopes,), visible=Some(RESULT)),
                    ),
                ),
                Section(
                    key="look",
                    opened=True,
                    rows=(
                        Layout(builder=Some(lambda identity: Ok((partial(_proof_control, identity),))), visible=Some(RESULT), prerequisites=(proof,)),
                        stacks.look,
                        Opens(target=_EFFECT_MENU, keywords={"text": "Add Effect"}, icon=Some("ADD")),
                        _effect_stack,
                        entry_editor.section,
                        stacks.section(),
                        meter,
                    ),
                ),
                Section(
                    key="views",
                    rows=(
                        Layout(rows=(camera_controls, styles), visible=Some(_VIEW)),
                        Layout(builder=Some(lambda identity: Ok((partial(_framing, identity),)))),
                        Layout(rows=(OperatorButton(target=camera_border), OperatorButton(target=selection_border)), visible=Some(_VIEW)),
                        *production,
                    ),
                ),
                Layout(rows=(Section(key="files", rows=(history.section(), delivery)),), visible=Some(_IMAGE)),
            ),
        ),
        at=Sidebar(space="VIEW_3D", category=_CATEGORY, icon=Some("IMAGE_DATA")),
        copies=(
            PanelCopy(at=Sidebar(space="IMAGE_EDITOR", category=_CATEGORY, icon=Some("IMAGE_DATA"))),
            PanelCopy(at=Sidebar(space="NODE_EDITOR", category=_CATEGORY, icon=Some("IMAGE_DATA")), condition=Some(_COMPOSITOR)),
        ),
        options=frozenset({"HIDE_HEADER"}),
    ),
    Append(target=VIEW3D_HT_header, rows=(_OPEN,)),
    Append(target=IMAGE_HT_header, rows=(_OPEN,)),
    Append(target=NODE_HT_header, rows=(_OPEN,), condition=Some(_COMPOSITOR)),
    Keymap(keymap="3D View", bindings=((_SHOW, Placement(show_darkroom)), (_FIND, Placement(_EFFECT_MENU)), (_REVIEW, Placement(review_render)))),
    Keymap(
        keymap="Image",
        bindings=((_SHOW, Placement(show_darkroom)), (_FIND, Placement(_EFFECT_MENU)), (_REVIEW, Placement(return_to_model)), (Chord(type="L", alt=1, shift=1), Placement(proof.opening))),
    ),
    Keymap(keymap="Node Editor", bindings=((_SHOW, Placement(show_darkroom)),)),
)


__all__ = ["rows"]
