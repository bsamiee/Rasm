"""Darkroom's sidebar tab: panels in the order a render becomes a delivered picture."""

from collections.abc import Callable, Iterable
from functools import partial
from typing import Final, override

from bl_ui.space_image import IMAGE_HT_header
from bl_ui.space_node import NODE_HT_header
from bl_ui.space_view3d import VIEW3D_HT_header
import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
from rasm.materials.designs.documents import DesignRows

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.input.keymaps import Chord, Keymap
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Declaration
from rasm.compositing.effects.entries import Enabled
from rasm.compositing.effects.records import Entry
from rasm.datablocks.rna.conditions import Condition, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.datablocks.rna.writes import assigned
from rasm.editors.elements.menus import Append
from rasm.editors.elements.panels import Panel, PanelCopy, Sidebar
from rasm.editors.image_editor.viewers import RENDER_SHOWN
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.containers import aligned
from rasm.editors.layout.controls import Collapsible, Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Keywords, Layout, RowContent
from rasm.editors.layout.sections import Section
from rasm.editors.layout.text import Label
from rasm.editors.screens.areas import EditorArea
from rasm.editors.screens.arrangements import Arrangement, EditorPlacement, EditorState
from rasm.materials.registration import MaterialRegistration
from rasm.materials.texture_maps.imports import import_texture_set
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render_outputs.paths.templates import ScenePaths
from rasm.scene_editing.lights.sun import SceneSun

from .catalog import CATEGORY, effect_chain
from .color.looks import film_controls
from .effects.finish.diagnostics import Difference, difference
from .effects.grade.primary import tone_deck
from .interchange import export_usd_collection, import_materialx, import_usd
from .render import queue
from .render.export import copied, layered, slots, still, tiff_layers
from .review.comparison import STRIP
from .review.image_editor import comparison, history, proof, scopes
from .review.metering import meter
from .review.scopes import cycle_loupe, PICTURE
from .review.viewer import hold_original, IMAGE_SPACE

# --- [VALUES] ---------------------------------------------------------------------------

VIEW_SPACE: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceView3D, ("type",), bpy.types.EnumProperty), accepted=(VIEW3D_HT_header.bl_space_type,))
COMPOSITOR: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ("tree_type",), bpy.types.EnumProperty), accepted=(rna_definition(bpy.types.CompositorNodeTree).identifier,))
TAB: Final = EditorState.of(bpy.types.Region, {("active_panel_category",): CATEGORY}, "UI")
EFFECT_MENU: Final = effect_chain.rows.commands.menu
daylight: Final = SceneSun()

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


def picture_status(_identity: Identity, context: bpy.types.Context) -> Iterable[str | Keywords]:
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


def output_status(identity: Identity, context: bpy.types.Context) -> Iterable[str]:
    """States the format, depth and file name a queued render writes."""
    for scene in context_member(context, bpy.types.Scene).to_option().to_list():
        settings = scene.render.image_settings
        template = ScenePaths.attachment.read(identity, scene).map(lambda held: held.template).default_value("")
        named = bpy.types.UILayout.enum_item_name(settings, "file_format", settings.file_format)
        yield " · ".join(filter(None, (named, f"{settings.color_depth}-bit", template)))


def readout(read: Callable[[Identity, bpy.types.Context], Iterable[str | Keywords]]) -> Layout:
    """Shows text read at each redraw."""
    return Layout(builder=Some(lambda identity: Ok((Label(text=partial(read, identity)),))))


# --- [COMMANDS]


def arranged(call: Call[Empty], *steps: Outcome[EditorState | EditorPlacement]) -> Outcome[Answer]:
    """Queues changes to the current editor in order."""
    return combined(EditorArea.current(call.context), accumulated(steps)).map(lambda at, updates: Arrangement(at=at, steps=updates)).bind(call.identity.scheduler.queued).map(lambda _: Done())


@Operator.of(Empty, condition=Some(VIEW_SPACE | IMAGE_SPACE | COMPOSITOR), icon=Some("IMAGE_DATA"), options=frozenset())
def show_darkroom(call: Call[Empty]) -> Outcome[Answer]:
    """Open Darkroom's tab in this editor's sidebar."""
    match call.context.space_data:
        case bpy.types.SpaceView3D() | bpy.types.SpaceImageEditor() | bpy.types.SpaceNodeEditor() as space:
            return arranged(call, EditorState.of(type(space), {("show_region_ui",): True}), TAB)
        case _:
            return Error(Fault.of(Reason.UNMET, CATEGORY, member="a 3D View, Image Editor or Compositor"))


@Operator.of(Empty, condition=Some(VIEW_SPACE | (IMAGE_SPACE & HoldsModel())), icon=Some("IMAGE_DATA"), options=frozenset())
def toggle_render_view(call: Call[Empty]) -> Outcome[Answer]:
    """Switch this 3D View to the render and back."""
    match call.context.space_data, call.context.scene:
        case bpy.types.SpaceImageEditor(), _:
            return arranged(call, Ok(EditorPlacement(ui_type=VIEW3D_HT_header.bl_space_type)))
        case _, bpy.types.Scene(render_image=bpy.types.Image() as result):
            shown = EditorState.of(bpy.types.SpaceImageEditor, {("image",): result, ("show_region_ui",): True})
            return arranged(call, shown.map(lambda state: EditorPlacement(ui_type=IMAGE_HT_header.bl_space_type, state=state)), TAB)
        case _:
            return Ok(Unchanged(reason="Render the scene first"))


@Operator.of(Empty, icon=Some("OVERLAY"))
def toggle_difference(call: Call[Empty]) -> Outcome[Answer]:
    """Preview what the effects change, leaving the render as it is."""

    def toggled(scene: bpy.types.Scene) -> Outcome[Answer]:
        match tuple(difference.entries(call.identity, scene)):
            case (*_, existing):
                return assigned(existing, {Enabled.PREVIEW.descriptor.member: not existing.enable_for_preview}).map(lambda _: Done())
            case _:
                return effect_chain.rows.placed(call.identity, scene, difference, Entry(Difference())).map(
                    lambda entry: Done() if effect_chain.rows.row(call.identity, entry) == Some(difference) else Unchanged(reason=f"{entry.name} is already in its place")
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
                        OperatorButton(target=Placement(bpy.ops.screen.screen_full_area, {"use_hide_panels": True}), keywords={"text": "Focus Mode"}, icon=Some("FULLSCREEN_ENTER")),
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
    panel(scopes.section, SHOWN),
    panel(
        Section(
            key="grade", opened=True, rows=(tone_deck, effect_chain.stack_editor.look, Collapsible(key=Some("film_stocks"), title=Some("Film Stocks"), default_closed=True, rows=(film_controls,)))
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
    panel(proof.section, SHOWN),
    panel(Section(key="export", opened=True, split=False, rows=(still, *layered, copied, tiff_layers)), (IMAGE_HT_header, RENDER_SHOWN | PICTURE)),
    panel(msgspec.structs.replace(queue.sections[0], rows=(readout(output_status), *queue.sections[0].rows)), VIEW, IMAGE, NODES, children=queue.sections[1:]),
    panel(Section(key="lighting", title=Some("Sun and Sky"), rows=(Layout(rows=(daylight.environment.section(), daylight.section()), prerequisites=(daylight,)),)), VIEW),
    panel(
        Section(
            key="materials",
            rows=(
                Layout(
                    rows=(
                        OperatorButton(target=import_texture_set, keywords={"text": "Import Texture Set..."}),
                        OperatorButton(target=import_materialx, keywords={"text": "Import MaterialX..."}),
                        DesignRows(),
                        row(OperatorButton(target=import_usd, keywords={"text": "Import USD..."}), OperatorButton(target=export_usd_collection, keywords={"text": "Export Collection as USD..."})),
                    ),
                    prerequisites=(MaterialRegistration(),),
                ),
            ),
        ),
        VIEW,
    ),
)
rows: Final[tuple[Declaration, ...]] = (
    *panels,
    Append(target=IMAGE_HT_header, rows=(OperatorButton(target=show_darkroom, keywords={"text": CATEGORY}),), condition=Some(PICTURE)),
    *(
        Keymap(
            keymap=keymap,
            bindings=(
                (Chord(type="D", alt=1, shift=1), Placement(show_darkroom)),
                *((Chord(type=key, alt=1, shift=1), placement) for key, placement in (("K", EFFECT_MENU.popup), ("R", Placement(toggle_render_view))) if keymap != "Node Editor"),
            ),
        )
        for keymap in ("3D View", "Image", "Node Editor")
    ),
)
