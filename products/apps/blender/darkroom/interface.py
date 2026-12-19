"""Darkroom editor interface: declarative Primary Tone Deck, Unified Strip (Looks, Viewport Styles, Parameter Test Strip, Views), Layers & Effects with signed-difference proof previews, Files Sentence with layered TIFF inspection, and Wave 6 workflow hooks."""

from collections.abc import Iterable, Mapping
from enum import auto, Enum, StrEnum
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, override

from bl_ui.space_image import IMAGE_HT_header
from bl_ui.space_node import NODE_HT_header
from bl_ui.space_view3d import VIEW3D_HT_header
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq

from rasm.blender.commands.invocations import Open
from rasm.blender.commands.keymaps import Chord, Keymap
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator, Placement, PopupKind, PopupTarget, Unchanged
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import Declaration
from rasm.blender.data.rna.conditions import Condition, Setting
from rasm.blender.data.rna.descriptors import Descriptor, written
from rasm.blender.data.rna.paths import root_in, rooted, Struct
from rasm.blender.data.rna.properties import enum_choices
from rasm.blender.render.compositor.effects import Entry
from rasm.blender.render.outputs.framing import camera_border, FrameSize, selection_border
from rasm.blender.render.outputs.paths import ScenePaths
from rasm.blender.settings.attachments import Attachment
from rasm.blender.ui.elements.menus import Append
from rasm.blender.ui.elements.panels import Panel, PanelCopy, Sidebar
from rasm.blender.ui.images.views import RESULT
from rasm.blender.ui.layout.lists import ItemList
from rasm.blender.ui.layout.members import Member
from rasm.blender.ui.layout.rows import aligned, Collapsible, FilePath, Keywords, Label, Layout, Opens, OperatorButton, Property, RowContent, SceneCompositorEffects, Separator
from rasm.blender.ui.layout.sections import Section
from rasm.blender.ui.screens.areas import Arrangement, EditorState, Located
from rasm.imaging.files.documents import Document
from rasm.records import Fault, joined, Outcome, Reason

from .catalog import chain, entry_editor, stacks, tiles
from .color.looks import film_controls
from .effects.finish.diagnostics import Difference, difference
from .effects.grade.primary import tone_deck
from .render.renders import delivery, production, render_picture
from .review.metering import meter
from .review.proof import finer_strip, proof, proof_revision, STRIP, strip_proof, wider_strip
from .review.results import clipped_summary, cycle_loupe, FrameCharts, history, hold_original, scopes, toggle_chrome
from .views import camera_controls, styles

# --- [TYPES] ----------------------------------------------------------------------------


class StripMode(Enum):
    """Active modality of Darkroom's unified strip."""

    LOOKS = auto()
    STYLES = auto()
    TEST_STRIP = auto()
    VIEWS = auto()


class WorkflowSlot(StrEnum):
    """Extension hook slots inside the Darkroom sidebar for sibling view, camera, lighting, and wall workflows."""

    STYLE_SLICES = "style_slices"
    CAMERA_PLAN = "camera_plan"
    LIGHT_EYEDROPPER = "light_eyedropper"
    MORNING_WALL = "morning_wall"
    NIGHT_QUEUE = "night_queue"
    FILES_EXTRAS = "files_extras"


# --- [CONSTANTS] ------------------------------------------------------------------------

CATEGORY: Final = "Darkroom"
VIEW_SPACE: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceView3D, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("VIEW_3D",))
IMAGE_SPACE: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("IMAGE_EDITOR",))
COMPOSITOR_SPACE: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, prop=bpy.types.SpaceNodeEditor.bl_rna.properties["tree_type"]), accepted=("CompositorNodeTree",))
BORDER_ENABLED: Final = Setting(descriptor=Descriptor(root=bpy.types.Scene, owner=("render",), prop=bpy.types.RenderSettings.bl_rna.properties["use_border"]))
EFFECT_MENU: Final = PopupTarget(chain.menu.key, PopupKind.MENU)
SHOW_CHORD: Final[Chord] = {"type": "D", "alt": 1, "shift": 1}
FIND_CHORD: Final[Chord] = {"type": "K", "alt": 1, "shift": 1}
REVIEW_CHORD: Final[Chord] = {"type": "R", "alt": 1, "shift": 1}
LOOKS_CHORD: Final[Chord] = {"type": "L", "alt": 1, "shift": 1}
STRIP_CHORD: Final[Chord] = {"type": "T", "alt": 1, "shift": 1}
TIFF_EXTENSIONS: Final = (".tif", ".tiff")
TIFF_GLOB: Final = "*.tif;*.tiff"
WORKFLOW_HOOKS: Final[dict[WorkflowSlot, list[RowContent]]] = {slot: [] for slot in WorkflowSlot}

# --- [MODELS] ---------------------------------------------------------------------------


class WorkflowStrip(bpy.types.PropertyGroup):
    """Active modality tab of the unified Darkroom strip on one screen."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Strip", description="Switch between Looks, Viewport Styles, Parameter Test Strip, and Views", items=enum_choices(StripMode))]


class TiffLayerRow(bpy.types.PropertyGroup):
    """Inspected layer row from a layered TIFF's tag 37724 header."""

    included: Annotated[bool, bpy.props.BoolProperty(name="Include", description="Mark layer for delivery inspection", default=True)]


class TiffInspection(bpy.types.PropertyGroup):
    """Scene state holding the inspected layered TIFF path and its read layer names."""

    filepath: Annotated[str, bpy.props.StringProperty(name="Layered TIFF", description="Layered TIFF path to inspect for Photoshop layer names", subtype="FILE_PATH")]
    inspected_path: Annotated[str, bpy.props.StringProperty(name="Inspected", description="Last layered TIFF successfully inspected", options={"HIDDEN", "SKIP_SAVE"})]
    layers: Annotated[bpy.types.bpy_prop_collection_idprop[TiffLayerRow], bpy.props.CollectionProperty(type=TiffLayerRow, name="Layers", description="Layer names read from the inspected TIFF")]


class ModelAvailable(Condition, frozen=True, kw_only=True):
    """Holds when the active Image Editor area also retains a 3D View space."""

    @override
    def holds(self, context: bpy.types.Context, item: Option[Struct] = NOTHING) -> bool:
        return context.area is not None and any(space.type == "VIEW_3D" for space in context.area.spaces)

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


class StripSelected(Condition, frozen=True, kw_only=True, eq=False):
    """Holds while the active screen's unified strip selects `mode`."""

    identity: Identity
    mode: StripMode

    @override
    def holds(self, context: bpy.types.Context, item: Option[Struct] = NOTHING) -> bool:
        return root_in(bpy.types.Screen, context).bind(lambda screen: WORKFLOW_STRIP.read(self.identity, screen).to_option()).map(lambda held: held.mode == self.mode.name).default_value(value=False)

    @property
    @override
    def message(self) -> str:
        return f"strip mode {self.mode.name}"


# --- [STATE] ----------------------------------------------------------------------------

MODEL_AVAILABLE: Final = IMAGE_SPACE & ModelAvailable()
WORKFLOW_STRIP: Final = Attachment(key="workflow_strip", form=WorkflowStrip, owner=bpy.types.Screen)
TIFF_INSPECTION: Final = Attachment(key="tiff_inspector", form=TiffInspection, owner=bpy.types.Scene)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [HOOKS]


def register_workflow_rows(slot: WorkflowSlot, *entries: RowContent) -> None:
    """Appends declarative rows into one `WorkflowSlot` for sibling workflows without creating circular imports."""
    bucket = WORKFLOW_HOOKS[slot]
    seq.iter(bucket.append)(entry for entry in entries if entry not in bucket)


def slot_layout(slot: WorkflowSlot, *, visible: Option[Condition] = NOTHING, extensions: Mapping[WorkflowSlot, tuple[RowContent, ...]] = MappingProxyType({})) -> Layout:
    """Declarative slot layout realizing both static `extensions` and registered `WORKFLOW_HOOKS` rows."""
    extra = extensions.get(slot, ())
    return Layout(builder=Some(lambda _identity: Ok((*extra, *WORKFLOW_HOOKS[slot]))), visible=visible)


# --- [READOUTS]


def picture_status(identity: Identity, context: bpy.types.Context) -> Iterable[str | Keywords]:
    """Read-only picture readiness line drawn in the Primary Tone Deck without touching pixels or data."""
    match context.scene:
        case bpy.types.Scene() if bpy.app.is_job_running("RENDER"):
            return ({"text": "Rendering", "icon": "TIME"},)
        case bpy.types.Scene(camera=None):
            return ({"text": "Choose a camera in Views", "icon": "CAMERA_DATA"},)
        case bpy.types.Scene() as scene if not tiles.has_proxy(identity, scene):
            return ({"text": "Render a picture to compare looks", "icon": "IMAGE_DATA"},)
        case _:
            return ()


def clipped_badge(identity: Identity, context: bpy.types.Context) -> Iterable[str | Keywords]:
    """Read-only `% clipped` union badge pulled from cached off-draw `CapturedFrame` counts."""
    summary = clipped_summary(identity, context)
    return ({"text": summary, "icon": "ERROR" if summary and not summary.startswith("0.0%") else "CHECKMARK"},) if summary else ()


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
            layers = "Multilayer" if settings.media_type == "MULTI_LAYER_IMAGE" or settings.file_format == "OPEN_EXR_MULTILAYER" else "Single layer"
            template = ScenePaths.attachment.read(identity, scene).map(lambda held: held.template).default_value("")
            parts = tuple(part for part in (fmt, depth, layers, template) if part)
            return (" · ".join(parts),) if parts else ()
        case _:
            return ()


def tiff_layer_included(identity: Identity) -> Outcome[tuple[RowContent, ...]]:
    """Resolves the registered `TiffLayerRow` collection subclass to build a declarative `Property` cell."""

    def row_cell(descriptor: Descriptor[bpy.types.CollectionProperty]) -> Outcome[tuple[RowContent, ...]]:
        row_type = option.of_optional(descriptor.prop.fixed_type).bind(lambda fixed: option.of_optional(bpy.types.PropertyGroup.bl_rna_get_subclass_py(fixed.identifier)))
        return row_type.to_result_with(lambda: Fault.of(Reason.ABSENT, TiffLayerRow, member="registered row class")).map(
            lambda form: (Property(target=Member(root=form, path=("included",)), keywords={"text": ""}),)
        )

    return TIFF_INSPECTION.bound(identity).bind(lambda attached: Descriptor.resolve(attached.form, ("layers",), bpy.types.CollectionProperty)).bind(row_cell)


def populate_tiff_layers(inspection: TiffInspection, path: Path) -> Outcome[int]:
    """Reads TIFF tag 37724 layer names via `Document.layer_names` off-draw and updates `inspection.layers`."""

    def applied(names: tuple[str, ...]) -> int:
        inspection.filepath = str(path)
        inspection.inspected_path = str(path)
        inspection.layers.clear()

        def added(name: str) -> None:
            row = inspection.layers.add()
            row.name = name
            row.included = True

        seq.iter(added)(names)
        return len(names)

    return Document.layer_names(path).map(applied)


def reveal_sidebar(identity: Identity, at: Located) -> Outcome[Answer]:
    """Opens the Darkroom sidebar tab in the active 3D View, Image Editor, or Compositor."""
    match at.area.spaces.active:
        case bpy.types.SpaceView3D() | bpy.types.SpaceImageEditor() | bpy.types.SpaceNodeEditor() as space:
            space.show_region_ui = True
            return (
                EditorState
                .of(bpy.types.Region, {("active_panel_category",): CATEGORY}, Some("UI"))
                .bind(lambda state: identity.scheduler.queued(Arrangement(at=at, steps=(state,))))
                .map(lambda _: Done())
            )
        case _:
            return Error(Fault.of(Reason.UNMET, CATEGORY, member="3D View, Image Editor, or Compositor"))


# --- [COMMANDS] -------------------------------------------------------------------------


@Operator.of(Empty, condition=Some(VIEW_SPACE | IMAGE_SPACE | COMPOSITOR_SPACE), icon=Some("IMAGE_DATA"), options=frozenset())
def show_darkroom(call: Call[Empty]) -> Outcome[Answer]:
    """Open Darkroom's sidebar tab in the current editor."""
    return Located.current(call.context).bind(partial(reveal_sidebar, call.identity))


@Operator.of(Empty, condition=Some(VIEW_SPACE), icon=Some("IMAGE_DATA"), options=frozenset())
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
                            return written(editor, ("image",), result).bind(lambda _: reveal_sidebar(call.identity, at))
                        case _:
                            return Error(Fault.of(Reason.UNMET, area, member="Image Editor"))

                return written(area, ("type",), "IMAGE_EDITOR").bind(fitted).or_else_with(lambda faults: written(area, ("ui_type",), prior).bind(lambda _: Error(faults)))
            case _:
                return Error(Fault.of(Reason.ABSENT, "Render Result", member="render a picture first"))

    return Located.current(call.context).bind(shown)


@Operator.of(Empty, condition=Some(MODEL_AVAILABLE), icon=Some("VIEW3D"), options=frozenset())
def return_to_model(call: Call[Empty]) -> Outcome[Answer]:
    """Restore the 3D editor in this area."""
    return rooted(bpy.types.Area, call.context).bind(lambda area: written(area, ("type",), "VIEW_3D")).map(lambda _: Done())


@Operator.of(Empty, icon=Some("OVERLAY"))
def toggle_difference_proof(call: Call[Empty]) -> Outcome[Answer]:
    """Toggle or place the signed-difference proof compositor effect over the active stack."""

    def toggled(scene: bpy.types.Scene) -> Outcome[Answer]:
        match tuple(difference.entries(call.identity, scene)):
            case (*_, existing):
                enabled = not existing.enable_for_preview
                return (
                    written(existing, ("enable_for_preview",), enabled)
                    .bind(lambda _: written(existing, ("enable_for_render",), enabled))
                    .map(lambda _: Done(notes=(("INFO", "Difference proof shown" if enabled else "Difference proof hidden"),)))
                )
            case _:
                return chain.placed(call.identity, scene, difference, Entry(record=Difference())).map(lambda _: Done(notes=(("INFO", "Placed signed-difference proof"),)))

    return rooted(bpy.types.Scene, call.context).bind(toggled)


@Operator.of(Empty, invoke=Some(Open[Empty](extensions=lambda _: TIFF_EXTENSIONS)), icon=Some("FILE_FOLDER"), options=frozenset())
def open_layered_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Browse for a layered TIFF and inspect its tag 37724 layer names."""

    def inspected(scene: bpy.types.Scene) -> Outcome[Answer]:
        match call.paths:
            case (chosen, *_):
                return TIFF_INSPECTION.read(call.identity, scene).bind(lambda held: populate_tiff_layers(held, chosen)).map(lambda count: Done(notes=(("INFO", f"Read {count} TIFF layer(s)"),)))
            case _:
                return Ok(Unchanged(reason="No TIFF file selected"))

    return rooted(bpy.types.Scene, call.context).bind(inspected)


@Operator.of(Empty, icon=Some("FILE_REFRESH"), options=frozenset())
def inspect_layered_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Inspect Photoshop layer names from the configured layered TIFF path without decoding pixels."""

    def inspected(scene: bpy.types.Scene) -> Outcome[Answer]:
        def read_path(held: TiffInspection) -> Outcome[Answer]:
            raw = held.filepath.strip()
            return (
                populate_tiff_layers(held, Path(bpy.path.abspath(raw))).map(lambda count: Done(notes=(("INFO", f"Read {count} TIFF layer(s)"),)))
                if raw
                else Error(Fault.of(Reason.ABSENT, "Layered TIFF", member="select a .tif or .tiff path"))
            )

        return TIFF_INSPECTION.read(call.identity, scene).bind(read_path)

    return rooted(bpy.types.Scene, call.context).bind(inspected)


@Operator.of(Empty, condition=Some(IMAGE_SPACE), icon=Some("IMAGE_DATA"), options=frozenset())
def inspect_active_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Inspect layer names from the active Image Editor's opened TIFF file."""

    def inspected(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor) -> Outcome[Answer]:
        raw = option.of_optional(space.image).map(lambda image: image.filepath.strip()).default_value("")
        path = Path(bpy.path.abspath(raw)) if raw else None
        return (
            TIFF_INSPECTION.read(call.identity, scene).bind(lambda held: populate_tiff_layers(held, path)).map(lambda count: Done(notes=(("INFO", f"Read {count} TIFF layer(s)"),)))
            if path is not None and path.suffix.lower() in TIFF_EXTENSIONS
            else Error(Fault.of(Reason.UNMET, "Active Image", member="opened .tif or .tiff image"))
        )

    space = root_in(bpy.types.Space, call.context).bind(lambda held: option.of_optional(try_downcast(bpy.types.SpaceImageEditor, held))).to_result_with(lambda: Fault.of(Reason.UNMET, "Image Editor"))
    return joined(inspected, rooted(bpy.types.Scene, call.context), space)


# --- [LAYOUTS] --------------------------------------------------------------------------


def strip_content(identity: Identity, extensions: Mapping[WorkflowSlot, tuple[RowContent, ...]]) -> Outcome[tuple[RowContent, ...]]:
    """Builds the four Unified Strip modalities conditioned on the active screen's `StripMode`."""
    ready = ProofReady(identity=identity)
    looks_rows = Layout(
        rows=(
            Layout(rows=(OperatorButton(target=proof.opening, condition=Some(ready), keywords={"text": "Compare Looks"}, icon=Some("ARROW_LEFTRIGHT")),), visible=Some(RESULT), prerequisites=(proof,)),
            stacks.look,
            film_controls,
        ),
        visible=Some(StripSelected(identity=identity, mode=StripMode.LOOKS)),
    )
    styles_rows = Layout(
        rows=(Layout(rows=(styles,), visible=Some(VIEW_SPACE)), slot_layout(WorkflowSlot.STYLE_SLICES, visible=Some(VIEW_SPACE), extensions=extensions)),
        visible=Some(StripSelected(identity=identity, mode=StripMode.STYLES)),
    )
    test_strip_rows = Layout(
        rows=(
            Layout(
                rows=(OperatorButton(target=strip_proof.opening, condition=Some(ready), keywords={"text": "Parameter Test Strip"}, icon=Some("SEQ_STRIP_DUPLICATE")),),
                visible=Some(RESULT),
                prerequisites=(strip_proof,),
            ),
            Property(target=Member(root=STRIP, path=("count",)), keywords={"slider": True}),
            Layout(rows=(OperatorButton(target=finer_strip, keywords={"text": "Finer"}), OperatorButton(target=wider_strip, keywords={"text": "Wider"})), container=Some(aligned)),
        ),
        visible=Some(StripSelected(identity=identity, mode=StripMode.TEST_STRIP)),
    )
    views_rows = Layout(
        rows=(
            Layout(rows=(camera_controls,), visible=Some(VIEW_SPACE)),
            slot_layout(WorkflowSlot.CAMERA_PLAN, visible=Some(VIEW_SPACE), extensions=extensions),
            Label(text=partial(framing_pixels, identity)),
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
                rows=(*production, slot_layout(WorkflowSlot.NIGHT_QUEUE, extensions=extensions), slot_layout(WorkflowSlot.MORNING_WALL, extensions=extensions)),
            ),
        ),
        visible=Some(StripSelected(identity=identity, mode=StripMode.VIEWS)),
    )
    return Ok((looks_rows, styles_rows, test_strip_rows, views_rows))


def workflow_panel(*, extensions: Mapping[WorkflowSlot, tuple[RowContent, ...]] = MappingProxyType({})) -> Panel:
    """Builds Darkroom's declarative sidebar panel with Primary Tone Deck, Unified Strip, Layers & Effects, and Files Sentence."""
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
                        Layout(builder=Some(lambda identity: Ok((Label(text=partial(picture_status, identity)),)))),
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
                            emboss=Some("NORMAL"),
                        ),
                        tone_deck,
                        Layout(
                            rows=(
                                Property(target=Member(root=FrameCharts.switches, path=("histogram",)), keywords={"toggle": True}, icon=Some("RNDCURVE")),
                                Layout(builder=Some(lambda identity: Ok((Label(text=partial(clipped_badge, identity)),))), ui_units_x=Some(8.0)),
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
                        Layout(rows=(Property(target=Member(root=WORKFLOW_STRIP, path=("mode",)), keywords={"expand": True}),), container=Some(aligned)),
                        Layout(builder=Some(lambda identity: strip_content(identity, extensions)), prerequisites=(proof, strip_proof, styles, camera_controls, film_controls)),
                    ),
                ),
                Collapsible(
                    key=Some("layers_and_effects"),
                    title=Some("Layers & Effects"),
                    default_closed=False,
                    rows=(
                        Layout(
                            rows=(
                                Property(target=Member(root=bpy.types.Scene, path=("render", "use_compositing")), keywords={"text": "Composite", "toggle": True}),
                                Opens(target=EFFECT_MENU, keywords={"text": "Add Effect"}, icon=Some("ADD")),
                                OperatorButton(target=toggle_difference_proof, keywords={"text": "Difference"}, icon=Some("OVERLAY")),
                            ),
                            container=Some(aligned),
                        ),
                        SceneCompositorEffects(),
                        entry_editor.section,
                        stacks.section(),
                        meter,
                        slot_layout(WorkflowSlot.LIGHT_EYEDROPPER, extensions=extensions),
                    ),
                ),
                Collapsible(
                    key=Some("files_sentence"),
                    title=Some("Files"),
                    default_closed=False,
                    rows=(
                        Layout(builder=Some(lambda identity: Ok((Label(text=partial(files_sentence, identity)),)))),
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
                        Separator(keywords={"type": "LINE"}),
                        Collapsible(
                            key=Some("layered_tiff_inspector"),
                            title=Some("Layered TIFF Inspector"),
                            default_closed=True,
                            rows=(
                                FilePath(target=Member(root=TIFF_INSPECTION, path=("filepath",)), open_operator=Some(open_layered_tiff), filter_glob=TIFF_GLOB, placeholder="Select layered TIFF…"),
                                Layout(
                                    rows=(
                                        OperatorButton(target=inspect_layered_tiff, keywords={"text": "Read Layers"}, icon=Some("FILE_REFRESH")),
                                        OperatorButton(target=inspect_active_tiff, keywords={"text": "Active Image"}, icon=Some("IMAGE_DATA"), condition=Some(IMAGE_SPACE)),
                                    ),
                                    container=Some(aligned),
                                ),
                                TIFF_LAYER_LIST,
                            ),
                        ),
                        slot_layout(WorkflowSlot.FILES_EXTRAS, extensions=extensions),
                    ),
                ),
            ),
        ),
        at=Sidebar(space="VIEW_3D", category=CATEGORY, icon=Some("IMAGE_DATA")),
        copies=(
            PanelCopy(at=Sidebar(space="IMAGE_EDITOR", category=CATEGORY, icon=Some("IMAGE_DATA"))),
            PanelCopy(at=Sidebar(space="NODE_EDITOR", category=CATEGORY, icon=Some("IMAGE_DATA")), condition=Some(COMPOSITOR_SPACE)),
        ),
        options=frozenset({"HIDE_HEADER"}),
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

TIFF_LAYER_LIST: Final = ItemList(
    key="tiff_layers",
    collection=Member(root=TIFF_INSPECTION, path=("layers",)),
    active=NOTHING,
    cells=(Layout(builder=Some(tiff_layer_included)),),
    absent=(Label(text="Inspect a layered TIFF to list its layers."),),
)
OPEN_BUTTON: Final = OperatorButton(target=show_darkroom, keywords={"text": CATEGORY})
rows: Final[tuple[Declaration, ...]] = (
    WORKFLOW_STRIP,
    TIFF_INSPECTION,
    workflow_panel(),
    Append(target=VIEW3D_HT_header, rows=(OPEN_BUTTON,)),
    Append(target=IMAGE_HT_header, rows=(OPEN_BUTTON,)),
    Append(target=NODE_HT_header, rows=(OPEN_BUTTON,), condition=Some(COMPOSITOR_SPACE)),
    Keymap(keymap="3D View", bindings=((SHOW_CHORD, Placement(show_darkroom)), (FIND_CHORD, Placement(EFFECT_MENU)), (REVIEW_CHORD, Placement(review_render)))),
    Keymap(
        keymap="Image",
        bindings=(
            (SHOW_CHORD, Placement(show_darkroom)),
            (FIND_CHORD, Placement(EFFECT_MENU)),
            (REVIEW_CHORD, Placement(return_to_model)),
            (LOOKS_CHORD, Placement(proof.opening)),
            (STRIP_CHORD, Placement(strip_proof.opening)),
        ),
    ),
    Keymap(keymap="Node Editor", bindings=((SHOW_CHORD, Placement(show_darkroom)),)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "TIFF_INSPECTION",
    "WORKFLOW_STRIP",
    "StripMode",
    "TiffInspection",
    "TiffLayerRow",
    "WorkflowSlot",
    "WorkflowStrip",
    "files_sentence",
    "inspect_active_tiff",
    "inspect_layered_tiff",
    "open_layered_tiff",
    "populate_tiff_layers",
    "register_workflow_rows",
    "return_to_model",
    "review_render",
    "rows",
    "show_darkroom",
    "toggle_difference_proof",
    "workflow_panel",
]
