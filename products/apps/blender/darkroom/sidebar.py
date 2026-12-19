"""Darkroom sidebar, editor transitions, and workflow extension rows."""

from collections.abc import Callable, Hashable, Iterable, Mapping
from enum import auto, Enum
from functools import partial
from types import MappingProxyType
from typing import Annotated, Final, override

from bl_ui.space_image import IMAGE_HT_header
from bl_ui.space_node import NODE_HT_header
from bl_ui.space_view3d import VIEW3D_HT_header
import bpy
from expression import Error, NOTHING, Ok, Option, Some

from rasm.blender.commands.keymaps import Chord, Keymap
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from rasm.blender.commands.placements import Placement
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import acquired_rows, Declaration
from rasm.blender.data.rna.conditions import Condition, Setting
from rasm.blender.data.rna.descriptors import Descriptor
from rasm.blender.data.rna.enums import enum_choices
from rasm.blender.data.rna.paths import rooted, Struct
from rasm.blender.data.rna.snapshots import assigned
from rasm.blender.render.compositor.effects import Entry
from rasm.blender.render.outputs.framing import camera_border, FrameSize, selection_border
from rasm.blender.render.outputs.paths import ScenePaths
from rasm.blender.settings.attachments import Attachment
from rasm.blender.ui.elements.menus import Append
from rasm.blender.ui.elements.panels import Panel, PanelCopy, Sidebar
from rasm.blender.ui.images.slices import SliceView
from rasm.blender.ui.images.views import RESULT
from rasm.blender.ui.layout.members import Member
from rasm.blender.ui.layout.rows import aligned, Collapsible, Keywords, Layout, native_row, OperatorButton, Property, RowContent
from rasm.blender.ui.layout.sections import Section
from rasm.blender.ui.layout.text import Label
from rasm.blender.ui.resources.icons import Icon
from rasm.blender.ui.screens.areas import Arrangement, Editor, EditorState, Located
from rasm.records.faults import combined, Fault, Outcome, Reason

from .catalog import effect_chain
from .color.looks import film_controls
from .effects.finish.diagnostics import Difference, difference
from .effects.grade.primary import tone_deck
from .render.workflow import delivery, production, render_picture
from .review.metering import meter
from .review.proof import finer_strip, proof, proof_revision, STRIP, strip_proof, wider_strip
from .review.results import clipping, cycle_loupe, FrameCharts, history, scopes
from .review.viewer import hold_original, IMAGE_SPACE, toggle_chrome
from .tiff import inspection
from .views import camera_controls, styles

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


# --- [CONSTANTS] ------------------------------------------------------------------------

CATEGORY: Final = "Darkroom"
VIEW_SPACE: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceView3D, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("VIEW_3D",))
COMPOSITOR_SPACE: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, prop=bpy.types.SpaceNodeEditor.bl_rna.properties["tree_type"]), accepted=("CompositorNodeTree",))
BORDER_ENABLED: Final = Setting(descriptor=Descriptor(root=bpy.types.Scene, owner=("render",), prop=bpy.types.RenderSettings.bl_rna.properties["use_border"]))
EFFECT_MENU: Final = effect_chain.rows.menu
SHOW_CHORD: Final[Chord] = {"type": "D", "alt": 1, "shift": 1}
FIND_CHORD: Final[Chord] = {"type": "K", "alt": 1, "shift": 1}
REVIEW_CHORD: Final[Chord] = {"type": "R", "alt": 1, "shift": 1}

# --- [MODELS] ---------------------------------------------------------------------------


class WorkflowStrip(bpy.types.PropertyGroup):
    """Active modality tab of the unified Darkroom strip on one screen."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Strip", description="Switch between Looks, Viewport Styles, Parameter Test Strip, and Views", items=enum_choices(StripMode))]


class ModelAvailable(Condition, frozen=True, kw_only=True):
    """Holds when the active Image Editor area also retains a 3D View space."""

    @override
    def holds(self, context: bpy.types.Context, item: Option[Struct] = NOTHING) -> bool:
        return context.area is not None and any(isinstance(space, bpy.types.SpaceView3D) for space in context.area.spaces)

    @property
    @override
    def message(self) -> str:
        return "this area holds a 3D View"


class ProofReady(Condition, frozen=True, kw_only=True, eq=False):
    """Holds while the active Image Editor can open Look or Test Strip slice comparisons."""

    identity: Identity

    @override
    def holds(self, context: bpy.types.Context, item: Option[Struct] = NOTHING) -> bool:
        return proof_revision(self.identity, context).is_some()

    @property
    @override
    def message(self) -> str:
        return "render a picture to compare slices"


# --- [STATE] ----------------------------------------------------------------------------

MODEL_AVAILABLE: Final = IMAGE_SPACE & ModelAvailable()
WORKFLOW_STRIP: Final = Attachment(key="workflow_strip", form=WorkflowStrip, owner=bpy.types.Screen)
STRIP_MODE: Final = Member(root=WORKFLOW_STRIP, path=("mode",))

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READOUTS]


def picture_status(identity: Identity, context: bpy.types.Context) -> Iterable[str | Keywords]:
    """Read-only picture readiness line drawn in the Primary Tone Deck without touching pixels or data."""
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


def framing_pixels(identity: Identity, context: bpy.types.Context) -> Iterable[str | Keywords]:
    """Read-only output frame resolution readout for the Views strip."""
    match context.scene, FrameSize().bound(identity):
        case bpy.types.Scene() as scene, Ok(framed):
            width, height = framed.read(scene).pixels()
            return (f"{width} x {height} px",)
        case _:
            return ()


def files_sentence(identity: Identity, context: bpy.types.Context) -> Iterable[str | Keywords]:
    """Pure read-only summary sentence describing output format, depth, layer packing, and naming template."""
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


def reveal_sidebar(call: Call[Empty], state: Outcome[EditorState], *, ui_type: str | None = None) -> Outcome[Answer]:
    """Applies the editor state before selecting the native sidebar category."""
    return (
        combined(
            lambda at, held, category: Arrangement(at=at, steps=(held if ui_type is None else Editor(ui_type=ui_type, state=held), category)),
            Located.current(call.context),
            state,
            EditorState.of(bpy.types.Region, {("active_panel_category",): CATEGORY}, Some("UI")),
        )
        .bind(call.identity.scheduler.queued)
        .map(lambda _: Done())
    )


# --- [COMMANDS] -------------------------------------------------------------------------


@Operator.of(Empty, condition=Some(VIEW_SPACE | IMAGE_SPACE | COMPOSITOR_SPACE), icon=Some("IMAGE_DATA"), options=frozenset())
def show_darkroom(call: Call[Empty]) -> Outcome[Answer]:
    """Open Darkroom's sidebar tab in the current editor."""
    match call.context.space_data:
        case bpy.types.SpaceView3D() | bpy.types.SpaceImageEditor() | bpy.types.SpaceNodeEditor() as space:
            return reveal_sidebar(call, EditorState.of(type(space), {("show_region_ui",): True}))
        case _:
            return Error(Fault.of(Reason.UNMET, CATEGORY, member="3D View, Image Editor, or Compositor"))


@Operator.of(Empty, condition=Some(VIEW_SPACE), icon=Some("IMAGE_DATA"), options=frozenset())
def review_render(call: Call[Empty]) -> Outcome[Answer]:
    """Review Render Result in this editor and keep its 3D view available."""
    match call.context.scene:
        case bpy.types.Scene(render_image=bpy.types.Image(type="RENDER_RESULT") as result):
            return reveal_sidebar(call, EditorState.of(bpy.types.SpaceImageEditor, {("image",): result, ("show_region_ui",): True}), ui_type="IMAGE_EDITOR")
        case _:
            return Error(Fault.of(Reason.ABSENT, "Render Result", member="render a picture first"))


@Operator.of(Empty, condition=Some(MODEL_AVAILABLE), icon=Some("VIEW3D"), options=frozenset())
def return_to_model(call: Call[Empty]) -> Outcome[Answer]:
    """Restore the 3D editor in this area."""
    return Located.current(call.context).bind(lambda at: call.identity.scheduler.queued(Arrangement(at=at, steps=(Editor(ui_type="VIEW_3D"),)))).map(lambda _: Done())


@Operator.of(Empty, icon=Some("OVERLAY"))
def toggle_difference_proof(call: Call[Empty]) -> Outcome[Answer]:
    """Toggle or place the signed-difference proof compositor effect over the active stack."""

    def toggled(scene: bpy.types.Scene) -> Outcome[Answer]:
        match tuple(difference.entries(call.identity, scene)):
            case (*_, existing):
                enabled = not existing.enable_for_preview
                return assigned(existing, {("enable_for_preview",): enabled, ("enable_for_render",): enabled}).map(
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

    return rooted(bpy.types.Scene, call.context).bind(toggled)


# --- [LAYOUTS] --------------------------------------------------------------------------


def readout(read: Callable[[Identity, bpy.types.Context], Iterable[str | Keywords]]) -> Layout:
    return Layout(builder=Some(lambda identity: Ok((Label(text=partial(read, identity)),))))


def strip_pages(extensions: Mapping[WorkflowSlot, tuple[RowContent, ...]], /) -> Mapping[StripMode, tuple[RowContent, ...]]:
    """Declares the strip pages and the resources their controls need."""

    def comparison[K: Hashable](view: SliceView[K], title: str, icon: Icon) -> Layout:
        return Layout(
            builder=Some(lambda identity: Ok((OperatorButton(target=view.opening, condition=Some(ProofReady(identity=identity)), keywords={"text": title}, icon=Some(icon)),))),
            visible=Some(RESULT),
            prerequisites=(view,),
        )

    return {
        StripMode.LOOKS: (comparison(proof, "Compare Looks", "ARROW_LEFTRIGHT"), effect_chain.stacks.look, film_controls),
        StripMode.STYLES: (Layout(rows=(styles, *extensions.get(WorkflowSlot.STYLE_SLICES, ())), visible=Some(VIEW_SPACE)),),
        StripMode.TEST_STRIP: (
            comparison(strip_proof, "Parameter Test Strip", "SEQ_STRIP_DUPLICATE"),
            Property(target=Member(root=STRIP, path=("count",)), keywords={"slider": True}),
            Layout(rows=(OperatorButton(target=finer_strip, keywords={"text": "Finer"}), OperatorButton(target=wider_strip, keywords={"text": "Wider"})), container=Some(aligned)),
        ),
        StripMode.VIEWS: (
            Layout(rows=(camera_controls, *extensions.get(WorkflowSlot.CAMERA_PLAN, ())), visible=Some(VIEW_SPACE)),
            readout(framing_pixels),
            Property(target=Member(root=bpy.types.Scene, path=("render", "resolution_percentage")), keywords={"text": "Scale", "slider": True}),
            Layout(
                rows=(
                    Property(target=Member(root=bpy.types.Scene, path=("render", "resolution_x")), keywords={"text": "Width"}),
                    Property(target=Member(root=bpy.types.Scene, path=("render", "resolution_y")), keywords={"text": "Height"}),
                ),
                container=Some(aligned),
            ),
            Property(target=Member(root=bpy.types.Scene, path=("render", "use_border")), keywords={"text": "Render Region"}),
            Layout(rows=(Property(target=Member(root=bpy.types.Scene, path=("render", "use_crop_to_border")), keywords={"text": "Crop to Region"}),), visible=Some(BORDER_ENABLED)),
            Layout(rows=(OperatorButton(target=camera_border), OperatorButton(target=selection_border)), container=Some(aligned), visible=Some(VIEW_SPACE)),
            Collapsible(
                key=Some("production_queue"),
                title=Some("Production & Queue"),
                default_closed=True,
                rows=(*production, *extensions.get(WorkflowSlot.NIGHT_QUEUE, ()), *extensions.get(WorkflowSlot.MORNING_WALL, ())),
            ),
        ),
    }


def workflow_panel(*, extensions: Mapping[WorkflowSlot, tuple[RowContent, ...]] = MappingProxyType({})) -> Panel:
    """Builds Darkroom's declarative sidebar panel with Primary Tone Deck, Unified Strip, Layers & Effects, and Files Sentence."""
    pages = strip_pages(extensions)

    def strip_content(identity: Identity) -> Outcome[tuple[RowContent, ...]]:
        return STRIP_MODE.realized(identity, bpy.types.EnumProperty).map(
            lambda member: tuple(Layout(rows=rows, visible=Some(Setting(descriptor=member.descriptor, accepted=(mode.name,)))) for mode, rows in pages.items())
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
                                Property(target=Member(root=FrameCharts.switches, path=("histogram",)), keywords={"toggle": True}, icon=Some("RNDCURVE")),
                                Layout(rows=(readout(clipped_badge),), style={"ui_units_x": 8.0}),
                            ),
                            container=Some(aligned),
                            visible=Some(RESULT),
                        ),
                        Layout(rows=(Collapsible(key=Some("scopes_and_overlays"), title=Some("Scopes & Overlays"), default_closed=True, rows=(scopes,)),), visible=Some(RESULT)),
                    ),
                ),
                Section(
                    key="unified_strip",
                    title=Some("Strip"),
                    opened=True,
                    rows=(
                        Layout(rows=(Property(target=STRIP_MODE, keywords={"expand": True}),), container=Some(aligned)),
                        Layout(builder=Some(strip_content), prerequisites=acquired_rows(row for rows in pages.values() for row in rows)),
                    ),
                ),
                Collapsible(
                    key=Some("layers_and_effects"),
                    title=Some("Layers & Effects"),
                    rows=(
                        Layout(
                            rows=(
                                Property(target=Member(root=bpy.types.Scene, path=("render", "use_compositing")), keywords={"text": "Composite", "toggle": True}),
                                EFFECT_MENU.opener(text="Add Effect", icon=Some("ADD")),
                                OperatorButton(target=toggle_difference_proof, keywords={"text": "Difference"}, icon=Some("OVERLAY")),
                            ),
                            container=Some(aligned),
                        ),
                        native_row(lambda layout: layout.template_scene_compositor_effects()),
                        effect_chain.editor.section,
                        effect_chain.stacks.section(),
                        meter,
                        *extensions.get(WorkflowSlot.LIGHT_EYEDROPPER, ()),
                    ),
                ),
                Collapsible(
                    key=Some("files_sentence"),
                    title=Some("Files"),
                    rows=(
                        readout(files_sentence),
                        Layout(
                            rows=(
                                Property(target=Member(root=bpy.types.Scene, path=("render", "image_settings", "file_format")), keywords={"text": ""}),
                                Property(target=Member(root=bpy.types.Scene, path=("render", "image_settings", "color_depth")), keywords={"text": ""}),
                                Property(target=Member(root=bpy.types.Scene, path=("render", "image_settings", "media_type")), keywords={"text": ""}),
                            ),
                            container=Some(aligned),
                        ),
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
        at=Sidebar(space="VIEW_3D", category=CATEGORY),
        copies=(PanelCopy(at=Sidebar(space="IMAGE_EDITOR", category=CATEGORY)), PanelCopy(at=Sidebar(space="NODE_EDITOR", category=CATEGORY), condition=Some(COMPOSITOR_SPACE))),
        icon="IMAGE_DATA",
        options=frozenset({"HIDE_HEADER"}),
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

OPEN_BUTTON: Final = OperatorButton(target=show_darkroom, keywords={"text": CATEGORY})
rows: Final[tuple[Declaration, ...]] = (
    WORKFLOW_STRIP,
    workflow_panel(),
    Append(target=VIEW3D_HT_header, rows=(OPEN_BUTTON,)),
    Append(target=IMAGE_HT_header, rows=(OPEN_BUTTON,)),
    Append(target=NODE_HT_header, rows=(OPEN_BUTTON,), condition=Some(COMPOSITOR_SPACE)),
    Keymap(keymap="3D View", bindings=((SHOW_CHORD, Placement(show_darkroom)), (FIND_CHORD, EFFECT_MENU.popup), (REVIEW_CHORD, Placement(review_render)))),
    Keymap(
        keymap="Image",
        bindings=(
            (SHOW_CHORD, Placement(show_darkroom)),
            (FIND_CHORD, EFFECT_MENU.popup),
            (REVIEW_CHORD, Placement(return_to_model)),
            ({"type": "L", "alt": 1, "shift": 1}, Placement(proof.opening)),
            ({"type": "T", "alt": 1, "shift": 1}, Placement(strip_proof.opening)),
        ),
    ),
    Keymap(keymap="Node Editor", bindings=((SHOW_CHORD, Placement(show_darkroom)),)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WorkflowSlot", "rows", "workflow_panel"]
