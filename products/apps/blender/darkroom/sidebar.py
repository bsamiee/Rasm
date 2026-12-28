"""Darkroom's sidebar tab: panels in the order a render becomes a delivered picture."""

from collections.abc import Callable, Iterable
from functools import partial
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
from rasm.editors.elements.menus import Append
from rasm.editors.elements.panels import Beside, Panel, PanelCopy, Sidebar
from rasm.editors.interface.panels import EditorRegion
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.containers import aligned
from rasm.editors.layout.controls import Collapsible, Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Keywords, Layout, RowContent
from rasm.editors.layout.sections import Section
from rasm.editors.layout.text import Label
from rasm.editors.screens.areas import EditorArea
from rasm.editors.screens.arrangements import Arrangement, EditorPlacement, EditorState
from rasm.lights.sun import SceneSun
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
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


def picture_status(_addon: Addon, context: bpy.types.Context) -> Iterable[str | Keywords]:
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


def readout(read: Callable[[Addon, bpy.types.Context], Iterable[str | Keywords]]) -> Layout:
    """Shows text read at each redraw."""
    return Layout(builder=Some(lambda addon: Ok((Label(text=partial(read, addon)),))))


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


def row(*rows: RowContent) -> Layout:
    """Joins buttons in one row."""
    return Layout(rows=rows, container=Some(aligned))


def panel(section: Section, *editors: tuple[type[VIEW3D_HT_header | IMAGE_HT_header | NODE_HT_header], Condition | None], children: tuple[Section, ...] = ()) -> Panel:
    """Places a section in the tab of each editor it serves."""
    placed = tuple(PanelCopy(at=Sidebar(space=header.bl_space_type, category=CATEGORY), condition=Some(condition) if condition is not None else NOTHING) for header, condition in editors)
    return Panel(section=section, at=placed[0].at, condition=placed[0].condition, copies=placed[1:], children=children)


# --- [COMPOSITION] ----------------------------------------------------------------------

VIEW: Final = (VIEW3D_HT_header, None)
IMAGE: Final = (IMAGE_HT_header, None)
SHOWN: Final = (IMAGE_HT_header, PICTURE)
ON_PICTURE: Final = EditorRegion(space=IMAGE_HT_header.bl_space_type, category=CATEGORY, condition=PICTURE)
NODES: Final = (NODE_HT_header, COMPOSITOR)
panels: Final = (
    panel(
        Section(
            key="picture",
            opened=True,
            split=False,
            rows=(
                readout(picture_status),
                row(
                    OperatorButton(target=slots.rendering, keywords={"text": "Render..."}, icon=Some("RENDER_STILL")),
                    Layout(rows=(OperatorButton(target=toggle_render_view, keywords={"text": "View Render"}),), visible=Some(VIEW_SPACE)),
                    Layout(rows=(OperatorButton(target=toggle_render_view, keywords={"text": "3D View"}, icon=Some("VIEW3D")),), visible=Some(IMAGE_SPACE & HoldsModel())),
                ),
                Layout(
                    rows=(
                        OperatorButton(target=hold_original, keywords={"text": "Original"}, icon=Some("HIDE_OFF")),
                        OperatorButton(target=cycle_loupe, keywords={"text": "Loupe"}, icon=Some("VIEWZOOM")),
                        OperatorButton(target=OperatorCall(bpy.ops.screen.screen_full_area, {"use_hide_panels": True}), keywords={"text": "Focus Mode"}, icon=Some("FULLSCREEN_ENTER")),
                    ),
                    container=Some(aligned),
                    visible=Some(PICTURE),
                ),
            ),
        ),
        VIEW,
        IMAGE,
        NODES,
        children=(
            msgspec.structs.replace(
                slots.section, key="render_overrides", rows=(Layout(rows=(OperatorButton(target=slots.viewporting, keywords={"text": "Render Viewport..."}),), prerequisites=(slots,)),)
            ),
        ),
    ),
    panel(
        Section(
            key="compare",
            opened=True,
            rows=(
                row(comparison.button(comparison.by_look, text="Compare Looks"), comparison.button(comparison.by_value, text="Test Strip")),
                Property(target=Member(root=STRIP, path=("count",))),
                Property(target=Member(root=STRIP, path=("spread",))),
            ),
        ),
        SHOWN,
        children=(history.section(),),
    ),
    scopes.panel.placed(ON_PICTURE),
    panel(
        Section(
            key="grade", opened=True, rows=(quick_grade, effect_chain.stack_editor.look, Collapsible(key=Some("film_stocks"), title=Some("Film Stocks"), default_closed=True, rows=(film_controls,)))
        ),
        VIEW,
        IMAGE,
        NODES,
        children=(meter,),
    ),
    panel(
        Section(
            key="effects",
            split=False,
            rows=(
                row(
                    Property(target=Member(root=bpy.types.Scene, path=("render", "use_compositing")), keywords={"toggle": True}),
                    EFFECT_MENU.opener(text="Add Effect", icon=Some("ADD")),
                    OperatorButton(target=toggle_difference, keywords={"text": "Difference"}),
                ),
                effect_chain.editor.stack,
            ),
        ),
        VIEW,
        IMAGE,
        NODES,
        children=(effect_chain.stack_editor.section(),),
    ),
    proof.panel.placed(ON_PICTURE),
    panel(Section(key="export", opened=True, split=False, rows=(still, *layered, copied, tiff_layers)), SHOWN),
    panel(msgspec.structs.replace(queue.sections[0], rows=(readout(output_status), *queue.sections[0].rows)), VIEW, IMAGE, NODES, children=queue.sections[1:]),
    panel(Section(key="lighting", title=Some("Sun and Sky"), rows=(Layout(rows=(daylight.environment.section(), daylight.section()), prerequisites=(daylight,)),)), VIEW),
)
declarations: Final[tuple[Declaration, ...]] = (
    *panels,
    Panel(section=effect_chain.stack_editor.section(), at=Beside(SCENE_PT_compositor_effects)),
    node_previews,
    Panel(section=node_previews.section(), at=Sidebar(space=NODE_HT_header.bl_space_type, category=CATEGORY, icon="IMAGE_DATA"), condition=Some(node_previews.condition)),
    Append(target=IMAGE_HT_header, rows=(OperatorButton(target=show_darkroom, keywords={"text": CATEGORY}),), condition=Some(PICTURE)),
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
