"""Darkroom's sidebar tab: every view, the picture on screen, its grade, and the files it is delivered as."""

from collections.abc import Iterable
from typing import Final, override

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
from bl_ui.space_image import IMAGE_HT_header
from bl_ui.space_node import NODE_HT_header
from bl_ui.space_view3d import VIEW3D_HT_header
import bpy
from expression import Error, NOTHING, Ok, Option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.data_paths import DataPath
from rasm.addons.layout.forms import Form
from rasm.addons.layout.items import Layout
from rasm.addons.layout.properties import properties, Property
from rasm.addons.layout.text import Label, Line
from rasm.addons.menus import Append
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Declaration
from rasm.addons.screens.areas import EditorArea
from rasm.addons.screens.arrangements import Arrangement, EditorPlacement, EditorState
from rasm.datablocks.rna.conditions import Condition, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.datablocks.rna.writes import write
from rasm.lights.panels.sun import SceneSun
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render.compositor_effects import Enabled
from rasm.render.execution.slots import RenderSlots
from rasm.render.node_previews.controls import NodePreview
from rasm.review.comparison import ComparisonLayout
from rasm.review.history import HISTORY

from .catalog import effect_chain
from .color.looks import apply_film_stock, open_look, save_look
from .effects.finish.instruments import Difference, difference
from .quick_grade import quick_grade
from .render import queue
from .render.export import delivery, single, slots
from .review.comparison import STRIP
from .review.image_editor import comparison, history, proof, scopes
from .review.metering import meter
from .review.scopes import cycle_loupe, PICTURE
from .review.viewer import hold_original, IMAGE_SPACE
from .views import copy_grade, HasViews, latest, views

# --- [VALUES] ---------------------------------------------------------------------------

CATEGORY: Final = "Darkroom"
VIEW_SPACE: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceView3D, "type", bpy.types.EnumProperty), accepted=(VIEW3D_HT_header.bl_space_type,))
COMPOSITOR: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, "tree_type", bpy.types.EnumProperty), accepted=(rna_definition(bpy.types.CompositorNodeTree).identifier,))
TAB: Final = EditorState.of(bpy.types.Region, {"active_panel_category": CATEGORY}, "UI")
EFFECT_MENU: Final = effect_chain.rows.commands.menu
daylight: Final = SceneSun()
node_previews: Final = NodePreview()

# --- [TYPES] ----------------------------------------------------------------------------


class HoldsModel(Condition, frozen=True, kw_only=True):
    """Holds in an Image Editor whose area was a 3D View before."""

    @override
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        return any(isinstance(space, bpy.types.SpaceView3D) for area in context_member(context, bpy.types.Area).to_option().to_list() for space in area.spaces)

    @property
    @override
    def message(self) -> str:
        return "an editor that was a 3D View"


class OwnsLight(Condition, frozen=True, kw_only=True, eq=False):
    """Holds in the view the others were copied from, whose sun lights all of them."""

    addon: Addon

    @override
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        return queue.sets.bound(self.addon).bind(lambda members: members.source(context)).to_option().filter(lambda source: source == context.scene).is_some()

    @property
    @override
    def message(self) -> str:
        return "the view holding the sun"


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READOUTS]


def picture_status(addon: Addon, context: bpy.types.Context) -> Iterable[str | Line]:
    """Shows the next step while there is no picture to work on."""
    match context.scene:
        case bpy.types.Scene() if bpy.app.is_job_running("RENDER"):
            return ({"text": "Rendering", "icon": "TIME"},)
        case bpy.types.Scene(camera=None):
            return ({"text": "Add a camera to render", "icon": "CAMERA_DATA"},)
        case bpy.types.Scene(render_image=None) as scene if latest(addon, scene).is_none():
            return ({"text": "Render the scene to begin", "icon": "IMAGE_DATA"},)
        case _:
            return ()


def light_owner(addon: Addon, context: bpy.types.Context) -> Iterable[str]:
    """Names the view holding the sun every view shares."""
    return (f"Every view shares the sun of {source.name}. Change it there" for source in addon.log.to_option(queue.sets.bound(addon).bind(lambda members: members.source(context))).to_list())


# --- [COMMANDS]


def arranged(call: Call, *steps: Outcome[EditorState | EditorPlacement]) -> Outcome[OperatorResult]:
    """Queues changes to the current editor in order."""
    return combined(EditorArea.current(call.context), accumulated(steps)).map(lambda at, updates: Arrangement(at=at, steps=updates)).bind(call.addon.scheduler.run).map(lambda _: Finished())


@Operator.of(condition=VIEW_SPACE | IMAGE_SPACE | COMPOSITOR, icon="IMAGE_DATA", options=frozenset())
def show_darkroom(call: Call) -> Outcome[OperatorResult]:
    """Open Darkroom's tab in this editor's sidebar."""
    match call.context.space_data:
        case bpy.types.SpaceView3D() | bpy.types.SpaceImageEditor() | bpy.types.SpaceNodeEditor() as space:
            return arranged(call, EditorState.of(type(space), {"show_region_ui": True}), TAB)
        case _:
            return Error(Fault.of(Reason.UNMET, CATEGORY, member="a 3D View, Image Editor or Compositor"))


@Operator.of(condition=VIEW_SPACE | (IMAGE_SPACE & HoldsModel()), icon="IMAGE_DATA", options=frozenset())
def toggle_render_view(call: Call) -> Outcome[OperatorResult]:
    """Switch this 3D View to the render and back."""
    match call.context.space_data, call.context.scene:
        case bpy.types.SpaceImageEditor(), _:
            return arranged(call, Ok(EditorPlacement(ui_type=VIEW3D_HT_header.bl_space_type)))
        case _, bpy.types.Scene(render_image=bpy.types.Image() as result):
            shown = EditorState.of(bpy.types.SpaceImageEditor, {"image": result, "show_region_ui": True})
            return arranged(call, shown.map(lambda state: EditorPlacement(ui_type=IMAGE_HT_header.bl_space_type, state=state)), TAB)
        case _, bpy.types.Scene() as scene:
            stored = latest(call.addon, scene).map(lambda render: HISTORY[call.addon].show(call.context, render).map(lambda _: Finished()))
            return stored.default_value(Ok(Cancelled(reason="Render the scene first")))
        case _:
            return Error(Fault.of(Reason.ABSENT, call.context, member="scene"))


@Operator.of(icon="OVERLAY")
def toggle_difference(call: Call) -> Outcome[OperatorResult]:
    """Preview what the effects change, leaving the render as it is."""

    def toggled(scene: bpy.types.Scene) -> Outcome[OperatorResult]:
        match tuple(difference.entries(call.addon, scene)):
            case (*_, existing):
                return write(existing, {Enabled.PREVIEW.descriptor.member: not existing.enable_for_preview}).map(lambda _: Finished())
            case _:
                return effect_chain.rows.assigned(call.addon, scene, Difference()).map(lambda _: Finished())

    return context_member(call.context, bpy.types.Scene).bind(toggled)


# --- [COMPOSITION] ----------------------------------------------------------------------

EDITORS: Final = (
    EditorRegion(space=VIEW3D_HT_header.bl_space_type, category=CATEGORY),
    EditorRegion(space=IMAGE_HT_header.bl_space_type, category=CATEGORY),
    EditorRegion(space=NODE_HT_header.bl_space_type, category=CATEGORY, condition=COMPOSITOR),
)
declarations: Final[tuple[Declaration, ...]] = (
    views.placed(*EDITORS, subpanels=(queue.queue,)),
    Panel(
        key="picture",
        items=(
            Label(picture_status),
            Layout.row(
                Button(slots.rendering, text="Render...", icon="RENDER_STILL"),
                Layout(Button(toggle_render_view, text="View Render"), visible=VIEW_SPACE),
                Layout(Button(toggle_render_view, text="3D View", icon="VIEW3D"), visible=IMAGE_SPACE & HoldsModel()),
                align=True,
            ),
            Layout.grid(
                Button(hold_original, text="Original", icon="HIDE_OFF"),
                Button(cycle_loupe, text="Loupe", icon="VIEWZOOM"),
                Button(OperatorCall(bpy.ops.screen.screen_full_area, {"use_hide_panels": True}), text="Focus Mode", icon="FULLSCREEN_ENTER"),
                Button(OperatorCall(history.compare.showing, {"mode": ComparisonLayout.SIDE_BY_SIDE.name}), text="Earlier"),
                comparison.button(comparison.by_look, text="Looks"),
                comparison.button(comparison.by_value, text="Test Strip"),
                columns=3,
                align=True,
                visible=PICTURE,
            ),
        ),
        use_property_split=False,
        subpanels=(
            msgspec.structs.replace(scopes.panel, condition=PICTURE, default_closed=True),
            Panel(
                key="compare",
                items=(*history.panel.items, Panel(key="test_strip", title="Test Strip", items=properties(STRIP, "count", "spread"), default_closed=True)),
                condition=PICTURE,
                default_closed=True,
            ),
            Panel(
                key="render_overrides",
                items=(Layout(Button(slots.viewporting, text="Render Viewport..."), prerequisites=(slots,)), Form(RenderSlots.override, retention=slots.retained)),
                default_closed=True,
            ),
        ),
    ).placed(*EDITORS),
    Panel(
        key="grade",
        items=(
            quick_grade,
            effect_chain.stack_editor.look,
            Layout.row(Button(open_look, text="Open Look..."), Button(save_look, text="Save Look..."), Button(apply_film_stock, enum="stock", expand=False, text="Film Stock"), align=True),
            Layout(Button(copy_grade, text="Copy to Other Views"), visible=HasViews()),
        ),
        subpanels=(
            Panel(
                key="effects",
                items=(
                    Layout.row(
                        Property(DataPath(bpy.types.Scene, "render.use_compositing"), toggle=True),
                        Button(EFFECT_MENU, icon="ADD", text="Add Effect"),
                        Button(toggle_difference, text="Difference"),
                        align=True,
                    ),
                    effect_chain.editor.stack,
                ),
                use_property_split=False,
                default_closed=True,
            ),
            msgspec.structs.replace(effect_chain.stack_editor.panel(), default_closed=True),
            meter,
        ),
    ).placed(*EDITORS),
    delivery.panel.placed(*EDITORS, subpanels=(msgspec.structs.replace(proof.panel, condition=PICTURE), msgspec.structs.replace(single, condition=PICTURE))),
    Panel(
        key="lighting",
        title="Sun and Sky",
        items=(
            Layout(
                build=lambda addon: Ok((Layout(daylight.environment.panel, daylight.panel, visible=OwnsLight(addon=addon)), Layout(Label(light_owner), visible=~OwnsLight(addon=addon)))),
                prerequisites=(daylight,),
            ),
        ),
        default_closed=True,
    ).placed(EDITORS[0]),
    effect_chain.stack_editor.panel().placed(EditorRegion.of(SCENE_PT_compositor_effects)),
    node_previews,
    msgspec.structs.replace(node_previews.panel(), icon="IMAGE_DATA").placed(EditorRegion(space=NODE_HT_header.bl_space_type, category=CATEGORY, condition=node_previews.condition)),
    Append(target=IMAGE_HT_header, items=(Button(show_darkroom, text=CATEGORY),), condition=PICTURE),
    *(
        Keymap(
            keymap,
            (
                (Chord(type="D", alt=1, shift=1), show_darkroom),
                *((Chord(type=key, alt=1, shift=1), placement) for key, placement in (("K", EFFECT_MENU.popup), ("R", OperatorCall(toggle_render_view))) if keymap != "Node Editor"),
            ),
        )
        for keymap in ("3D View", "Image", "Node Editor")
    ),
)
