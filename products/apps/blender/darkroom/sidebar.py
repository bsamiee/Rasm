"""Darkroom sidebar, editor transitions, and workflow extension rows."""

from collections.abc import Callable, Hashable, Iterable, Mapping
from enum import auto, Enum
from functools import partial
from itertools import chain
from types import MappingProxyType
from typing import Annotated, Final, override, TYPE_CHECKING

from bl_ui.space_image import IMAGE_HT_header
from bl_ui.space_node import NODE_HT_header
from bl_ui.space_view3d import VIEW3D_HT_header
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from rasm.editors.images.views import RESULT
from rasm.editors.resources.icons import Icon

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.input.keymaps import Chord, Keymap
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Declaration
from rasm.addons.settings.attachments import Attachment
from rasm.compositing.effects.entries import Enabled
from rasm.compositing.effects.records import Entry
from rasm.datablocks.rna.conditions import Condition, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.datablocks.rna.values import Scalar
from rasm.datablocks.rna.writes import assigned
from rasm.editors.elements.menus import Append
from rasm.editors.elements.panels import Panel, PanelCopy, Sidebar
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.containers import aligned
from rasm.editors.layout.controls import Collapsible, Property
from rasm.editors.layout.members import bound, LocatedMembers, Member
from rasm.editors.layout.rows import Keywords, Layout, native_row, realized, RowContent, RowDraw
from rasm.editors.layout.sections import Section
from rasm.editors.layout.text import Label
from rasm.editors.screens.areas import Located
from rasm.editors.screens.arrangements import Arrangement, Editor, EditorState
from rasm.materials.designs.documents import DesignRows
from rasm.materials.registration import MaterialRegistration
from rasm.materials.texture_maps.imports import import_texture_set
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render_outputs.framing.overscan import camera_border, Framed, FrameSize, selection_border
from rasm.render_outputs.paths.templates import ScenePaths
from rasm.scene_editing.lights.sun import SceneSun
from rasm.scene_editing.viewport.comparison import SliceView

from .catalog import CATEGORY, effect_chain
from .color.looks import film_controls
from .effects.finish.diagnostics import Difference, difference
from .effects.grade.primary import tone_deck
from .interchange import export_usd_collection, import_materialx, import_usd
from .render.workflow import delivery, production, render_picture
from .review.metering import meter
from .review.proof import finer_strip, proof, proof_capture, STRIP, strip_proof, wider_strip
from .review.results import clipping, cycle_loupe, FrameCharts, history, scopes
from .review.viewer import hold_original, IMAGE_SPACE, toggle_chrome
from .tiff import inspection
from .views import camera_controls, styles

if TYPE_CHECKING:
    from bpy.stub_internal.rna_enums import EventTypeItems

# --- [VALUES] ---------------------------------------------------------------------------

VIEW_SPACE: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceView3D, ("type",), bpy.types.EnumProperty), accepted=(VIEW3D_HT_header.bl_space_type,))
COMPOSITOR_SPACE: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ("tree_type",), bpy.types.EnumProperty), accepted=(rna_definition(bpy.types.CompositorNodeTree).identifier,))
BORDER_ENABLED: Final = Equals(descriptor=Descriptor.of(bpy.types.Scene, ("render", "use_border"), bpy.types.BoolProperty))
EFFECT_MENU: Final = effect_chain.rows.commands.menu
daylight: Final = SceneSun()
SIDEBAR_TAB: Final = EditorState.of(bpy.types.Region, {("active_panel_category",): CATEGORY}, Some("UI"))

# --- [TYPES] ----------------------------------------------------------------------------


class StripMode(Enum):
    """Active modality of Darkroom's unified strip."""

    LOOKS = auto()
    STYLES = auto()
    TEST_STRIP = auto()
    VIEWS = auto()


class WorkflowSlot(Enum):
    """Extension hook slots inside the Darkroom sidebar for sibling view, camera, lighting, and wall workflows."""

    STYLE_SLICES = auto()
    CAMERA_PLAN = auto()
    LIGHT_EYEDROPPER = auto()
    MORNING_WALL = auto()
    NIGHT_QUEUE = auto()
    FILES_EXTRAS = auto()


class WorkflowStrip(bpy.types.PropertyGroup):
    """Active modality tab of the unified Darkroom strip on one screen."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Strip", items=enum_items(StripMode))]


class ModelAvailable(Condition, frozen=True, kw_only=True):
    """Holds when the active Image Editor area also retains a 3D View space."""

    @override
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        return any(isinstance(space, bpy.types.SpaceView3D) for area in context_member(context, bpy.types.Area).to_option().to_list() for space in area.spaces)

    @property
    @override
    def message(self) -> str:
        return "this area holds a 3D View"


MODEL_AVAILABLE: Final = IMAGE_SPACE & ModelAvailable()


class ProofReady(Condition, frozen=True, kw_only=True, eq=False):
    """Holds while the active Image Editor can open Look or Test Strip slice comparisons."""

    identity: Identity

    @override
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        return proof_capture(self.identity, context).is_some()

    @property
    @override
    def message(self) -> str:
        return "render a picture to compare slices"


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READOUTS]


def picture_status(identity: Identity, context: bpy.types.Context) -> Iterable[str | Keywords]:
    """Shows the next step toward a picture for review."""
    match context.scene:
        case bpy.types.Scene() if bpy.app.is_job_running("RENDER"):
            return ({"text": "Rendering", "icon": "TIME"},)
        case bpy.types.Scene(camera=None):
            return ({"text": "Choose a camera in Views", "icon": "CAMERA_DATA"},)
        case bpy.types.Scene() as scene if not effect_chain.tiles.has_proxy(identity, scene):
            return ({"text": "Render a picture to compare looks", "icon": "IMAGE_DATA"},)
        case _:
            return ()


def clipped_badge(identity: Identity, context: bpy.types.Context) -> Iterable[str | Keywords]:
    """Shows cached highlight clipping for the displayed render."""
    return tuple({"text": f"{counts.high_percent:.1f}% clipped", "icon": "ERROR" if counts.high_union_count else "CHECKMARK"} for counts in clipping(identity, context).to_list())


def framing_pixels(framed: Framed, context: bpy.types.Context) -> Iterable[str]:
    """Shows the output width and height in pixels."""
    return (f"{width} x {height} px" for scene in context_member(context, bpy.types.Scene).to_option().to_list() for width, height in (framed.read(scene).pixels(),))


def files_sentence(identity: Identity, context: bpy.types.Context) -> Iterable[str | Keywords]:
    """Shows the output format, depth, media type, and naming template."""
    match context.scene:
        case bpy.types.Scene() as scene:
            settings = scene.render.image_settings
            fmt = bpy.types.UILayout.enum_item_name(settings, "file_format", settings.file_format) or settings.file_format
            depth = f"{settings.color_depth}-bit"
            media = bpy.types.UILayout.enum_item_name(settings, "media_type", settings.media_type)
            template = ScenePaths.attachment.read(identity, scene).map(lambda held: held.template).default_value("")
            return (" · ".join(filter(None, (fmt, depth, media, template))),)
        case _:
            return ()


# --- [COMMANDS]


def arrange_editor(call: Call[Empty], *steps: Outcome[EditorState | Editor]) -> Outcome[Answer]:
    """Queues the live editor updates in order through one arrangement."""
    return combined(Located.current(call.context), accumulated(steps)).map(lambda at, updates: Arrangement(at=at, steps=updates)).bind(call.identity.scheduler.queued).map(lambda _: Done())


@Operator.of(Empty, condition=Some(VIEW_SPACE | IMAGE_SPACE | COMPOSITOR_SPACE), icon=Some("IMAGE_DATA"), options=frozenset())
def show_darkroom(call: Call[Empty]) -> Outcome[Answer]:
    """Open Darkroom's sidebar tab in the current editor."""
    match call.context.space_data:
        case bpy.types.SpaceView3D() | bpy.types.SpaceImageEditor() | bpy.types.SpaceNodeEditor() as space:
            return arrange_editor(call, EditorState.of(type(space), {("show_region_ui",): True}), SIDEBAR_TAB)
        case _:
            return Error(Fault.of(Reason.UNMET, CATEGORY, member="3D View, Image Editor, or Compositor"))


@Operator.of(Empty, condition=Some(VIEW_SPACE), icon=Some("IMAGE_DATA"), options=frozenset())
def review_render(call: Call[Empty]) -> Outcome[Answer]:
    """Review Render Result in this editor and keep its 3D view available."""
    match call.context.scene:
        case bpy.types.Scene(render_image=bpy.types.Image(type="RENDER_RESULT") as result):
            state = EditorState.of(bpy.types.SpaceImageEditor, {("image",): result, ("show_region_ui",): True})
            return arrange_editor(call, state.map(lambda held: Editor(ui_type=IMAGE_HT_header.bl_space_type, state=held)), SIDEBAR_TAB)
        case _:
            return Error(Fault.of(Reason.ABSENT, "Render Result", member="render a picture first"))


@Operator.of(Empty, condition=Some(MODEL_AVAILABLE), icon=Some("VIEW3D"), options=frozenset())
def return_to_model(call: Call[Empty]) -> Outcome[Answer]:
    """Restore the 3D editor in this area."""
    return arrange_editor(call, Ok(Editor(ui_type=VIEW3D_HT_header.bl_space_type)))


@Operator.of(Empty, icon=Some("OVERLAY"))
def toggle_difference_proof(call: Call[Empty]) -> Outcome[Answer]:
    """Toggle or place the signed-difference proof compositor effect over the active stack."""

    def toggled(scene: bpy.types.Scene) -> Outcome[Answer]:
        match tuple(difference.entries(call.identity, scene)):
            case (*_, existing):
                enabled = not existing.enable_for_preview
                return assigned(existing, {flag.descriptor.member: enabled for flag in Enabled}).map(
                    lambda _: Done(notes=(("INFO", "Difference proof shown" if enabled else "Difference proof hidden"),))
                )
            case _:
                return effect_chain.rows.placed(call.identity, scene, difference, Entry(Difference())).map(
                    lambda entry: (
                        Done(notes=(("INFO", "Placed signed-difference proof"),))
                        if effect_chain.rows.row(call.identity, entry) == Some(difference)
                        else Unchanged(reason=f"{entry.name} occupies the diagnostics slot")
                    )
                )

    return context_member(call.context, bpy.types.Scene).bind(toggled)


# --- [LAYOUTS]


def render_property(*path: str, **keywords: Scalar) -> Property:
    """Draws an RNA property under the current scene's render settings."""
    return Property(target=Member(root=bpy.types.Scene, path=("render", *path)), keywords=keywords)


def workflow_panel(*, extensions: Mapping[WorkflowSlot, tuple[RowContent, ...]] = MappingProxyType({})) -> Panel:
    """Builds the sidebar with optional rows contributed by other workflows."""
    pages = strip_pages(extensions)

    def strip_content(identity: Identity) -> Outcome[tuple[RowContent, ...]]:
        return (
            accumulated(realized(rows, identity) for rows in pages.values())
            .bind(lambda draws: bound(identity, (STRIP_MODE,), partial(draw_strip, dict(zip((mode.name for mode in pages), draws, strict=True)))))
            .map(lambda draw: (draw,))
        )

    return Panel(
        section=Section(
            key="editor_workflow",
            title=Some(CATEGORY),
            opened=True,
            split=False,
            rows=(
                Section(
                    key="tone_deck",
                    title=Some("Tone Deck"),
                    opened=True,
                    rows=(
                        readout(picture_status),
                        Layout(
                            rows=(
                                render_picture,
                                Layout(rows=(OperatorButton(target=review_render, keywords={"text": "Review"}),), visible=Some(VIEW_SPACE)),
                                Layout(rows=(OperatorButton(target=return_to_model, keywords={"text": "Model"}),), visible=Some(MODEL_AVAILABLE)),
                            ),
                            container=Some(aligned),
                        ),
                        Layout(
                            rows=(
                                OperatorButton(target=hold_original, keywords={"text": "Original"}, icon=Some("HIDE_OFF")),
                                OperatorButton(target=cycle_loupe, keywords={"text": "Loupe"}, icon=Some("VIEWZOOM")),
                                OperatorButton(target=toggle_chrome, keywords={"text": "Chrome"}, icon=Some("FULLSCREEN_ENTER")),
                            ),
                            container=Some(aligned),
                            visible=Some(IMAGE_SPACE),
                            style={"emboss": "NORMAL"},
                        ),
                        tone_deck,
                        Layout(
                            rows=(
                                Layout(
                                    rows=(
                                        Property(target=Member(root=FrameCharts.switches, path=("histogram",)), keywords={"toggle": True}, icon=Some("RNDCURVE")),
                                        Layout(rows=(readout(clipped_badge),), style={"ui_units_x": 8.0}),
                                    ),
                                    container=Some(aligned),
                                ),
                                Collapsible(key=Some("scopes_and_overlays"), title=Some("Scopes & Overlays"), default_closed=True, rows=(scopes,)),
                            ),
                            visible=Some(RESULT),
                        ),
                    ),
                ),
                Section(
                    key="unified_strip",
                    title=Some("Strip"),
                    opened=True,
                    rows=(Layout(builder=Some(strip_content), prerequisites=(*STRIP_MODE.prerequisites, *acquired_rows(chain.from_iterable(pages.values())))),),
                ),
                Collapsible(
                    key=Some("layers_and_effects"),
                    title=Some("Layers & Effects"),
                    rows=(
                        Layout(
                            rows=(
                                render_property("use_compositing", text="Composite", toggle=True),
                                EFFECT_MENU.opener(text="Add Effect", icon=Some("ADD")),
                                OperatorButton(target=toggle_difference_proof, keywords={"text": "Difference"}),
                            ),
                            container=Some(aligned),
                        ),
                        effect_chain.editor.stack,
                        effect_chain.stack_editor.section(),
                        meter,
                        *extensions.get(WorkflowSlot.LIGHT_EYEDROPPER, ()),
                    ),
                ),
                Collapsible(
                    key=Some("files_sentence"),
                    title=Some("Files"),
                    rows=(
                        readout(files_sentence),
                        Layout(rows=tuple(render_property("image_settings", name, text="") for name in ("file_format", "color_depth", "media_type")), container=Some(aligned)),
                        Property(target=Member(root=ScenePaths.attachment, path=("template",)), keywords={"text": "Template"}),
                        delivery,
                        Layout(rows=(history.section(),), visible=Some(IMAGE_SPACE)),
                        native_row(lambda layout: layout.separator(type="LINE")),
                        inspection,
                        *extensions.get(WorkflowSlot.FILES_EXTRAS, ()),
                    ),
                ),
            ),
        ),
        at=Sidebar(space=VIEW3D_HT_header.bl_space_type, category=CATEGORY),
        copies=tuple(PanelCopy(at=Sidebar(space=header.bl_space_type, category=CATEGORY), condition=condition) for header, condition, _, _ in _EDITORS[1:]),
        icon="IMAGE_DATA",
        options=frozenset({"HIDE_HEADER"}),
    )


def strip_pages(extensions: Mapping[WorkflowSlot, tuple[RowContent, ...]], /) -> Mapping[StripMode, tuple[RowContent, ...]]:
    """Declares the strip pages and the resources their controls need."""

    def comparison[K: Hashable](view: SliceView[K], title: str, icon: Icon) -> Layout:
        return Layout(
            builder=Some(lambda identity: Ok((OperatorButton(target=view.opening, condition=Some(ProofReady(identity=identity)), keywords={"text": title}, icon=Some(icon)),))),
            visible=Some(RESULT),
            prerequisites=(view,),
        )

    return {
        StripMode.LOOKS: (comparison(proof, "Compare Looks", "ARROW_LEFTRIGHT"), effect_chain.stack_editor.look, film_controls),
        StripMode.STYLES: (
            Layout(
                rows=(
                    styles,
                    OperatorButton(target=import_texture_set, keywords={"text": "Import Texture Set"}),
                    OperatorButton(target=import_materialx, keywords={"text": "Import MaterialX"}),
                    DesignRows(),
                    Layout(
                        rows=(OperatorButton(target=import_usd, keywords={"text": "Import USD"}), OperatorButton(target=export_usd_collection, keywords={"text": "Export Collection USD"})),
                        container=Some(aligned),
                    ),
                    *extensions.get(WorkflowSlot.STYLE_SLICES, ()),
                ),
                visible=Some(VIEW_SPACE),
                prerequisites=(MaterialRegistration(),),
            ),
        ),
        StripMode.TEST_STRIP: (
            comparison(strip_proof, "Parameter Test Strip", "SEQ_STRIP_DUPLICATE"),
            Property(target=Member(root=STRIP, path=("count",)), keywords={"slider": True}),
            Layout(rows=(OperatorButton(target=finer_strip, keywords={"text": "Finer"}), OperatorButton(target=wider_strip, keywords={"text": "Wider"})), container=Some(aligned)),
        ),
        StripMode.VIEWS: (
            Layout(rows=(camera_controls, *extensions.get(WorkflowSlot.CAMERA_PLAN, ())), visible=Some(VIEW_SPACE)),
            Layout(rows=(daylight.environment.section(), daylight.section()), visible=Some(VIEW_SPACE), prerequisites=(daylight,)),
            Layout(builder=Some(lambda identity: FrameSize().bound(identity).map(lambda framed: (Label(text=partial(framing_pixels, framed)),))), prerequisites=FrameSize.prerequisites),
            render_property("resolution_percentage", text="Scale", slider=True),
            Layout(rows=(render_property("resolution_x", text="Width"), render_property("resolution_y", text="Height")), container=Some(aligned)),
            render_property(BORDER_ENABLED.descriptor.prop.identifier, text="Render Region"),
            Layout(rows=(render_property("use_crop_to_border", text="Crop to Region"),), visible=Some(BORDER_ENABLED)),
            Layout(rows=(OperatorButton(target=camera_border), OperatorButton(target=selection_border)), container=Some(aligned), visible=Some(VIEW_SPACE)),
            Collapsible(
                key=Some("production_queue"),
                title=Some("Production & Queue"),
                default_closed=True,
                rows=(*production, *extensions.get(WorkflowSlot.NIGHT_QUEUE, ()), *extensions.get(WorkflowSlot.MORNING_WALL, ())),
            ),
        ),
    }


def draw_strip(pages: Mapping[str, RowDraw], members: LocatedMembers, layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context, /) -> None:
    """Draws the selector and page from the same bound screen member."""
    _, (settings, field) = members[0]
    aligned(layout).prop(settings, field, expand=True)
    seq.iter(lambda draw: draw(layout, holder, context))(option.of_optional(pages.get(getattr(settings, field))).to_list())


def readout(read: Callable[[Identity, bpy.types.Context], Iterable[str | Keywords]]) -> Layout:
    return Layout(builder=Some(lambda identity: Ok((Label(text=partial(read, identity)),))))


# --- [COMPOSITION] ----------------------------------------------------------------------

STRIP_MODE: Final = Member(root=Attachment(key="workflow_strip", form=WorkflowStrip, owner=bpy.types.Screen), path=("mode",))
_OPEN_BUTTON: Final = OperatorButton(target=show_darkroom, keywords={"text": CATEGORY})
_EDITORS: Final[tuple[tuple[type[VIEW3D_HT_header | IMAGE_HT_header | NODE_HT_header], Option[Condition], str, tuple[tuple["EventTypeItems", Placement], ...]], ...]] = (
    (VIEW3D_HT_header, NOTHING, "3D View", (("K", EFFECT_MENU.popup), ("R", Placement(review_render)))),
    (IMAGE_HT_header, NOTHING, "Image", (("K", EFFECT_MENU.popup), ("R", Placement(return_to_model)), ("L", Placement(proof.opening)), ("T", Placement(strip_proof.opening)))),
    (NODE_HT_header, Some[Condition](COMPOSITOR_SPACE), "Node Editor", ()),
)
rows: Final[tuple[Declaration, ...]] = (
    workflow_panel(),
    *(Append(target=header, rows=(_OPEN_BUTTON,), condition=condition) for header, condition, _, _ in _EDITORS),
    *(Keymap(keymap=keymap, bindings=tuple((Chord(type=key, alt=1, shift=1), target) for key, target in (("D", _OPEN_BUTTON.placement), *bindings))) for _, _, keymap, bindings in _EDITORS),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WorkflowSlot", "rows", "workflow_panel"]
