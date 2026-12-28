"""Darkroom's sidebar tab: panels in the order a render becomes a delivered picture."""

from collections.abc import Iterable
from typing import Final, override

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
from bl_ui.space_image import IMAGE_HT_header
from bl_ui.space_node import NODE_HT_header
from bl_ui.space_view3d import VIEW3D_HT_header
import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declaration
from rasm.compositing.effects.entries import Enabled
from rasm.compositing.effects.records import Entry
from rasm.datablocks.rna.conditions import Condition, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.datablocks.rna.writes import assigned
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.data_paths import DataPath
from rasm.editors.interface.forms import Form
from rasm.editors.interface.items import Content, Layout
from rasm.editors.interface.menus import Append
from rasm.editors.interface.panels import EditorRegion, Panel
from rasm.editors.interface.properties import Property
from rasm.editors.interface.text import Label, Line
from rasm.editors.screens.areas import EditorArea
from rasm.editors.screens.arrangements import Arrangement, EditorPlacement, EditorState
from rasm.lights.sun import SceneSun
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render.execution.slots import RenderSlots
from rasm.render.node_previews.controls import NodePreview
from rasm.render.paths.templates import ScenePaths

from .catalog import effect_chain
from .color.looks import film_controls
from .effects.finish.instruments import Difference, difference
from .quick_grade import quick_grade
from .render import queue
from .render.export import copied, layered, slots, still, tiff_layers
from .review.comparison import STRIP
from .review.image_editor import comparison, history, proof, scopes
from .review.metering import meter
from .review.scopes import cycle_loupe, PICTURE
from .review.viewer import hold_original, IMAGE_SPACE

# --- [VALUES] ---------------------------------------------------------------------------

CATEGORY: Final = "Darkroom"
VIEW_SPACE: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceView3D, ("type",), bpy.types.EnumProperty), accepted=(VIEW3D_HT_header.bl_space_type,))
COMPOSITOR: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ("tree_type",), bpy.types.EnumProperty), accepted=(rna_definition(bpy.types.CompositorNodeTree).identifier,))
TAB: Final = EditorState.of(bpy.types.Region, {("active_panel_category",): CATEGORY}, "UI")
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


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READOUTS]


def picture_status(_addon: Addon, context: bpy.types.Context) -> Iterable[str | Line]:
    """Shows the next step while there is no picture to work on."""
    match context.scene:
        case bpy.types.Scene() if bpy.app.is_job_running("RENDER"):
            return ({"text": "Rendering", "icon": "TIME"},)
        case bpy.types.Scene(camera=None):
            return ({"text": "Add a camera to render", "icon": "CAMERA_DATA"},)
        case bpy.types.Scene(render_image=None):
            return ({"text": "Render the scene to begin", "icon": "IMAGE_DATA"},)
        case _:
            return ()


def output_status(addon: Addon, context: bpy.types.Context) -> Iterable[str]:
    """States the format, depth and file name a queued render writes."""
    for scene in context_member(context, bpy.types.Scene).to_option().to_list():
        settings = scene.render.image_settings
        template = ScenePaths.attachment.read(addon, scene).map(lambda held: held.template).default_value("")
        named = bpy.types.UILayout.enum_item_name(settings, "file_format", settings.file_format)
        yield " · ".join(filter(None, (named, f"{settings.color_depth}-bit", template)))


# --- [COMMANDS]


def arranged(call: Call, *steps: Outcome[EditorState | EditorPlacement]) -> Outcome[OperatorResult]:
    """Queues changes to the current editor in order."""
    return combined(EditorArea.current(call.context), accumulated(steps)).map(lambda at, updates: Arrangement(at=at, steps=updates)).bind(call.addon.scheduler.run).map(lambda _: Finished())


@Operator.of(condition=VIEW_SPACE | IMAGE_SPACE | COMPOSITOR, icon="IMAGE_DATA", options=frozenset())
def show_darkroom(call: Call) -> Outcome[OperatorResult]:
    """Open Darkroom's tab in this editor's sidebar."""
    match call.context.space_data:
        case bpy.types.SpaceView3D() | bpy.types.SpaceImageEditor() | bpy.types.SpaceNodeEditor() as space:
            return arranged(call, EditorState.of(type(space), {("show_region_ui",): True}), TAB)
        case _:
            return Error(Fault.of(Reason.UNMET, CATEGORY, member="a 3D View, Image Editor or Compositor"))


@Operator.of(condition=VIEW_SPACE | (IMAGE_SPACE & HoldsModel()), icon="IMAGE_DATA", options=frozenset())
def toggle_render_view(call: Call) -> Outcome[OperatorResult]:
    """Switch this 3D View to the render and back."""
    match call.context.space_data, call.context.scene:
        case bpy.types.SpaceImageEditor(), _:
            return arranged(call, Ok(EditorPlacement(ui_type=VIEW3D_HT_header.bl_space_type)))
        case _, bpy.types.Scene(render_image=bpy.types.Image() as result):
            shown = EditorState.of(bpy.types.SpaceImageEditor, {("image",): result, ("show_region_ui",): True})
            return arranged(call, shown.map(lambda state: EditorPlacement(ui_type=IMAGE_HT_header.bl_space_type, state=state)), TAB)
        case _:
            return Ok(Cancelled(reason="Render the scene first"))


@Operator.of(icon="OVERLAY")
def toggle_difference(call: Call) -> Outcome[OperatorResult]:
    """Preview what the effects change, leaving the render as it is."""

    def toggled(scene: bpy.types.Scene) -> Outcome[OperatorResult]:
        match tuple(difference.entries(call.addon, scene)):
            case (*_, existing):
                return assigned(existing, {Enabled.PREVIEW.descriptor.member: not existing.enable_for_preview}).map(lambda _: Finished())
            case _:
                return effect_chain.rows.placed(call.addon, scene, difference, Entry(Difference())).map(
                    lambda entry: Finished() if effect_chain.rows.row(call.addon, entry) == Some(difference) else Cancelled(reason=f"{entry.name} is already in its place")
                )

    return context_member(call.context, bpy.types.Scene).bind(toggled)


# --- [PANELS]


def row(*rows: Content) -> Layout:
    """Joins buttons in one row."""
    return Layout.row(*rows, align=True)


def panel(content: Panel, *editors: tuple[type[VIEW3D_HT_header | IMAGE_HT_header | NODE_HT_header], Condition | None], children: tuple[Panel, ...] = ()) -> Panel:
    """Places a panel in the tab of each editor it serves."""
    return content.placed(*(EditorRegion(space=header.bl_space_type, category=CATEGORY, condition=condition) for header, condition in editors), subpanels=children)


# --- [COMPOSITION] ----------------------------------------------------------------------

VIEW: Final = (VIEW3D_HT_header, None)
IMAGE: Final = (IMAGE_HT_header, None)
SHOWN: Final = (IMAGE_HT_header, PICTURE)
ON_PICTURE: Final = EditorRegion(space=IMAGE_HT_header.bl_space_type, category=CATEGORY, condition=PICTURE)
NODES: Final = (NODE_HT_header, COMPOSITOR)
panels: Final = (
    panel(
        Panel(
            key="picture",
            items=(
                Label(picture_status),
                row(
                    Button(slots.rendering, text="Render...", icon="RENDER_STILL"),
                    Layout(Button(toggle_render_view, text="View Render"), visible=VIEW_SPACE),
                    Layout(Button(toggle_render_view, text="3D View", icon="VIEW3D"), visible=IMAGE_SPACE & HoldsModel()),
                ),
                Layout.row(
                    Button(hold_original, text="Original", icon="HIDE_OFF"),
                    Button(cycle_loupe, text="Loupe", icon="VIEWZOOM"),
                    Button(OperatorCall(bpy.ops.screen.screen_full_area, {"use_hide_panels": True}), text="Focus Mode", icon="FULLSCREEN_ENTER"),
                    align=True,
                    visible=PICTURE,
                ),
            ),
            use_property_split=False,
        ),
        VIEW,
        IMAGE,
        NODES,
        children=(
            Panel(
                key="render_overrides",
                items=(Layout(Button(slots.viewporting, text="Render Viewport..."), prerequisites=(slots,)), Form(RenderSlots.override, retention=slots.retained)),
                default_closed=True,
            ),
        ),
    ),
    panel(
        Panel(
            key="compare",
            items=(
                row(comparison.button(comparison.by_look, text="Compare Looks"), comparison.button(comparison.by_value, text="Test Strip")),
                Property(DataPath(STRIP, "count")),
                Property(DataPath(STRIP, "spread")),
            ),
        ),
        SHOWN,
        children=(history.panel,),
    ),
    scopes.panel.placed(ON_PICTURE),
    panel(
        Panel(key="grade", items=(quick_grade, effect_chain.stack_editor.look, Panel(key="film_stocks", title="Film Stocks", items=(film_controls,), default_closed=True))),
        VIEW,
        IMAGE,
        NODES,
        children=(meter,),
    ),
    panel(
        Panel(
            key="effects",
            items=(
                row(Property(DataPath(bpy.types.Scene, "render.use_compositing"), toggle=True), Button(EFFECT_MENU, icon="ADD", text="Add Effect"), Button(toggle_difference, text="Difference")),
                effect_chain.editor.stack,
            ),
            use_property_split=False,
            default_closed=True,
        ),
        VIEW,
        IMAGE,
        NODES,
        children=(effect_chain.stack_editor.panel(),),
    ),
    proof.panel.placed(ON_PICTURE),
    panel(Panel(key="export", items=(still, *layered, copied, tiff_layers), use_property_split=False), SHOWN),
    panel(msgspec.structs.replace(queue.batch.panel, items=(Label(output_status), *queue.batch.panel.items)), VIEW, IMAGE, NODES, children=queue.panels),
    panel(Panel(key="lighting", title="Sun and Sky", items=(Layout(daylight.environment.panel, daylight.panel, prerequisites=(daylight,)),), default_closed=True), VIEW),
)
declarations: Final[tuple[Declaration, ...]] = (
    *panels,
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
