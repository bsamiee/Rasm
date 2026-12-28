"""Renders and files browsed in the Image Editor, one compared with another, and a picture shown as it was before its effects."""

from collections.abc import Callable, Hashable, Mapping
from contextlib import nullcontext
from enum import auto, Enum
from functools import cached_property, partial
from itertools import chain
from types import MappingProxyType
from typing import Annotated, Final, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import HandlerTrigger, Overlay, RedrawTrigger
from rasm.addons.drawing.textures import TextureCache
from rasm.addons.icons import Icon, PREVIEWS
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.data_paths import DataPath
from rasm.addons.layout.items import Layout, separator
from rasm.addons.layout.properties import icon_view, Property
from rasm.addons.layout.text import Label
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.gestures import Travel
from rasm.addons.operators.modal import Modal
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.areas import AreaRef, EditorArea
from rasm.addons.screens.image_editor import draw_masks, image_editors, shown_image
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import property_definitions, PropertyCallbacks
from rasm.addons.theme import Color, display_color, Metrics
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem, IconedItem, items_or_none
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import display_view, image_editor_view, NO_LOOK
from rasm.rasters.analysis.comparison import Comparison, Metric, Severity, Threshold
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Fault, Faults, Outcome, Reason
from rasm.records.files import make_folder
from rasm.records.trees import Deleted, Edit, Inserted, Moved
from rasm.render.capture.frames import CompletedRender
from rasm.review.comparison import ImageComparison
from rasm.review.history import HISTORY, scene_linear
from rasm.review.stored_renders import StoredRender

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [VALUES] ---------------------------------------------------------------------------

BEFORE_TEXTURES: Final = Resource[TextureCache[None]](made=lambda _addon: nullcontext(TextureCache()), renewed=lambda _held: TextureCache())

IMAGE_SPACE: Final = Equals(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("IMAGE_EDITOR",))
NEUTRAL_VIEW: Final = MappingProxyType[str, Value]({
    f"view_settings.{key}": value for key, value in (("look", NO_LOOK), ("exposure", 0.0), ("gamma", 1.0), ("use_white_balance", False), ("use_curve_mapping", False))
})
VIEW_DESCRIPTORS: Final = tuple(Descriptor.of(bpy.types.Scene, path, bpy.types.Property) for path in NEUTRAL_VIEW)

# --- [TYPES] ----------------------------------------------------------------------------


class Baseline(Enum):
    """Picture drawn as before frame: the last render the shown one's camera made before it, a stored render someone picks, or the shown render ahead of its compositor effects."""

    PREVIOUS_RENDER = auto()
    STORED_RENDER = auto()
    VIEW_LAYER = auto()


class Browsing(bpy.types.PropertyGroup):
    """History browser of one window manager: what the before frame shows, the stored render picked for it by key and in a gallery, and the difference tint."""

    baseline: Annotated[
        str, bpy.props.EnumProperty(name="Before Frame", description="Last render of this camera, a stored render, or the shown render's view layer ahead of scene effects", items=enum_items(Baseline))
    ]
    picked: Annotated[str, bpy.props.StringProperty(name="Stored Render", description="Key of the stored render picked as before frame", options={"HIDDEN"})]
    shown: Annotated[str, bpy.props.EnumProperty(name="Before", description="Stored render drawn as before frame", items=())]
    difference: Annotated[bool, bpy.props.BoolProperty(name="Difference", description="Tint pixels by perceived difference from the before frame")]


class Finding(bpy.types.PropertyGroup):
    """Stored render a search finds."""

    render: Annotated[str, bpy.props.EnumProperty(name="Render", description="Stored render to compare with", items=())]


class Noting(bpy.types.PropertyGroup):
    """Note on a stored render."""

    note: Annotated[str, bpy.props.StringProperty(name="Note", description="Stored render note")]


class ReferenceFrame(msgspec.Struct, frozen=True, kw_only=True):
    """Resolved comparison sources, their display formation, and live captions."""

    shown: CompletedRender
    reference: CompletedRender
    raw: bool
    projection: DisplayView
    formation: DisplayView
    captions: tuple[str, str]

    @property
    def revision(self) -> Hashable:
        """Identifies the immutable source generations and effective before display."""
        return self.shown, self.reference, self.raw, self.formation

    def formed(self, shown: ImageFile) -> Outcome[NDArray[numpy.float32]]:
        """Forms the reference for the exact view selected from the shown EXR."""
        eye = option.of_optional(shown.header.get_string_attribute("view")).filter(bool)
        source = scene_linear(self.reference, raw=True, view=eye) if self.raw else self.reference.read(view=eye)
        return source.bind(lambda file: self.formation.form(self.reference.config, file.rgba(), file.colorspace))


class HistoryBrowser(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render history browsing and before frame selection per window manager."""

    icon: Icon
    view: Callable[[Addon, bpy.types.Scene], Outcome[DisplayView]] = lambda _addon, scene: Ok(display_view(scene))
    gates: tuple[Threshold, ...] = (
        Threshold(metric=Metric.PSNR, advisory=35.0, refuse=30.0),
        Threshold(metric=Metric.NRMSE, advisory=0.05, refuse=0.10),
        Threshold(metric=Metric.SSIM, advisory=0.98, refuse=0.95),
    )

    # --- [BROWSING]

    @cached_property
    def browsing(self) -> Attachment[Browsing]:
        """Browser of each window manager, whose gallery picks a stored render."""
        return Attachment(
            key="history",
            form=Browsing,
            owner=bpy.types.WindowManager,
            callbacks=lambda addon: {
                "shown": PropertyCallbacks[Browsing](
                    items=lambda _owner, _context: self.listed(addon, lambda render: render.title), get=lambda _owner: self.picked(addon), set=partial(self.picking, addon)
                )
            },
        )

    @staticmethod
    def listed(addon: Addon, name: Callable[[StoredRender], str]) -> tuple[IconedItem | EnumItem, *tuple[IconedItem | EnumItem, ...]]:
        """Items of the stored renders newest first under their pictures, the `NONE` item while none is stored."""
        history, previews = HISTORY[addon], PREVIEWS[addon]
        return items_or_none(
            tuple(
                (key, name(render), render.summary, previews.get(key).map(lambda preview: preview.icon_id).default_value(0), history.item(render.key))
                for render in history.stored.renders
                for key in (render.key.hex(),)
            )
        )

    def picked(self, addon: Addon) -> int:
        """Returns the item of the render drawn as before frame, zero while there is none."""
        return self.chosen(addon, bpy.context).map(lambda render: HISTORY[addon].item(render.key)).default_value(0)

    @staticmethod
    def picking(addon: Addon, owner: Browsing, value: int) -> None:
        """Picks the stored render of an item as before frame."""
        history = HISTORY[addon]
        owner.picked = next((render.key.hex() for render in history.stored.renders if history.item(render.key) == value), owner.picked)
        owner.baseline = Baseline.STORED_RENDER.name

    def browsed(self, addon: Addon, context: bpy.types.Context) -> Outcome[Browsing]:
        """Returns the window manager's browser."""
        return combined(self.browsing.bound(addon), context_member(context, bpy.types.WindowManager)).map(lambda bound, window_manager: bound.struct(window_manager))

    def chosen(self, addon: Addon, context: bpy.types.Context) -> Outcome[StoredRender]:
        """Returns the stored render the gallery shows and every command reads: the last of the shown one's camera before it, or the picked one."""
        history = HISTORY[addon]

        def found(browser: Browsing) -> Outcome[StoredRender]:
            previous = history.shown(context).bind(history.stored.before)
            picked = option.of_optional(next((render for render in history.stored.renders if render.key.hex() == browser.picked), None))
            match Baseline[browser.baseline]:
                case Baseline.PREVIOUS_RENDER:
                    render, member = previous, "earlier render from this camera"
                case Baseline.STORED_RENDER:
                    render, member = picked, "picked render"
                case Baseline.VIEW_LAYER:
                    render, member = picked.or_else(previous), "render to compare with"
            return render.to_result_with(partial(Fault.of, Reason.ABSENT, "Render history", member=member))

        return self.browsed(addon, context).bind(found)

    @staticmethod
    def caption(addon: Addon, context: bpy.types.Context) -> Outcome[str]:
        """Returns the shown render's history name, or the image's own for one the history holds no entry of."""
        image = context_member(context, bpy.types.SpaceImageEditor).bind(lambda space: shown_image(space).to_result_with(partial(Fault.of, Reason.ABSENT, space, member="image")))
        return image.map(lambda shown: HISTORY[addon].shown(context).map(lambda render: render.title).default_value(shown.name))

    def described(self, addon: Addon, context: bpy.types.Context) -> tuple[str, ...]:
        """Returns when the chosen render was made and its note, or why there is none."""
        return self.chosen(addon, context).map(lambda render: tuple(filter(None, (render.made, render.note)))).default_with(lambda faults: tuple(fault.message for fault in faults))

    # --- [FRAMES]

    @staticmethod
    def read(addon: Addon, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Image, ImageFile, CompletedRender]]:
        """Reads the shown stored render and its scene-linear pixels."""
        return HISTORY[addon].selected(context).bind(lambda held: scene_linear(held[1]).map(lambda file: (held[0], file, held[1])))

    def reference(self, addon: Addon, context: bpy.types.Context, baseline: Baseline, image: bpy.types.Image, shown: CompletedRender) -> Outcome[ReferenceFrame]:
        """Resolves the before source and both display views without decoding pixels."""
        config = shown.config
        projection = image_editor_view(context, image, config)
        caption = self.caption(addon, context)

        def selected(render: StoredRender) -> Outcome[tuple[CompletedRender, str]]:
            return HISTORY[addon].completed(render, config).map(lambda frame: (frame, render.title))

        def stored(source: tuple[CompletedRender, str], title: str, display: DisplayView) -> ReferenceFrame:
            frame, name = source
            return ReferenceFrame(shown=shown, reference=frame, raw=False, projection=display, formation=display, captions=(name, title))

        def raw(formation: DisplayView, title: str, display: DisplayView) -> ReferenceFrame:
            return ReferenceFrame(shown=shown, reference=shown, raw=True, projection=display, formation=formation, captions=("Before effects", title))

        match baseline:
            case Baseline.PREVIOUS_RENDER | Baseline.STORED_RENDER:
                return combined(self.chosen(addon, context).bind(selected), caption, projection).map(stored)
            case Baseline.VIEW_LAYER:
                return combined(context_member(context, bpy.types.Scene).bind(partial(self.view, addon)), caption, projection).map(raw)

    def side(
        self, addon: Addon, context: bpy.types.Context, baseline: Baseline, shown: tuple[bpy.types.Image, ImageFile, CompletedRender]
    ) -> Outcome[tuple[NDArray[numpy.float32], str, str, DisplayView]]:
        """Returns the formed baseline with captions and the shown buffer's color view."""
        image, file, completed = shown

        def prepared(reference: ReferenceFrame) -> Outcome[tuple[NDArray[numpy.float32], str, str, DisplayView]]:
            return reference.formed(file).map(lambda plane: (plane, *reference.captions, reference.projection))

        return self.reference(addon, context, baseline, image, completed).bind(prepared)

    def before(self, addon: Addon) -> Outcome[Option[tuple[gpu.types.GPUTexture, tuple[str, str]]]]:
        """Reuses the before texture until its source or effective viewing transform changes."""
        context, textures = bpy.context, BEFORE_TEXTURES[addon]

        def picture(reference: ReferenceFrame) -> Outcome[Option[tuple[gpu.types.GPUTexture, tuple[str, str]]]]:
            revision = reference.revision

            def prepare() -> Outcome[tuple[gpu.types.GPUTexture, None]]:
                return scene_linear(reference.shown).bind(reference.formed).bind(lambda pixels: textures.stored(revision, pixels, 4, frozenset(), metadata=None))

            return textures.shown(revision).map(Ok).default_with(prepare).map(lambda held: Some((held[0], reference.captions)))

        def source(browser: Browsing, shown: tuple[bpy.types.Image, CompletedRender]) -> Outcome[ReferenceFrame]:
            return self.reference(addon, context, Baseline[browser.baseline], *shown)

        return combined(self.browsed(addon, context), HISTORY[addon].displayed(context)).bind(source).bind(picture).or_else_with(_unless_absent)

    def compared(self, addon: Addon, context: bpy.types.Context) -> Outcome[Comparison]:
        """Compares the browser's before frame with the shown buffer through the selected OCIO viewing pipeline."""
        return combined(self.browsed(addon, context), self.read(addon, context)).bind(lambda browsed, frame: self.measured(addon, context, Baseline[browsed.baseline], frame))

    def measured(self, addon: Addon, context: bpy.types.Context, baseline: Baseline, shown: tuple[bpy.types.Image, ImageFile, CompletedRender]) -> Outcome[Comparison]:
        """Compares the shown frame with its baseline in the editor's display encoding."""
        config = PyOpenColorIO.GetCurrentConfig()

        def compared(side: tuple[NDArray[numpy.float32], str, str, DisplayView]) -> Outcome[Comparison]:
            before, _, _, view = side
            output = view.display_colorspace(config).or_else_with(lambda: view.colorspace(config).filter(lambda space: not space.isData()))
            colorspace = output.to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName() or config, member=f"{view.display}/{view.view}"))
            return combined(view.form(config, shown[1].rgba(), shown[1].colorspace), colorspace).bind(
                lambda form, colorspace: Comparison.of(before, form, config, colorspace.getName(), data_range=1.0)
            )

        return self.side(addon, context, baseline, shown).bind(compared)

    def difference(self, addon: Addon, metrics: Metrics) -> Outcome[Option[tuple[tuple[gpu.types.GPUTexture, Color], ...]]]:
        """Returns the perceptual difference tint in the theme's error text color while difference shows, measured once per pair of renders and view."""
        tint = display_color(metrics.preferences.themes[0].info.info_error_text)
        context, textures = bpy.context, BEFORE_TEXTURES[addon]

        def masked(baseline: Baseline, image: bpy.types.Image, frame: CompletedRender) -> Outcome[tuple[gpu.types.GPUTexture, None]]:
            def measured(key: Hashable) -> Outcome[tuple[gpu.types.GPUTexture, None]]:
                return (
                    scene_linear(frame)
                    .bind(lambda file: self.measured(addon, context, baseline, (image, file, frame)))
                    .map(lambda comparison: comparison.perceptual[..., 0])
                    .bind(lambda plane: textures.stored(key, plane, 4, frozenset(), metadata=None))
                )

            return (
                self
                .reference(addon, context, baseline, image, frame)
                .map(lambda reference: (Comparison, reference.revision, reference.projection))
                .bind(lambda key: textures.shown(key).map(Ok).default_with(lambda: measured(key)))
            )

        def shown(browser: Browsing) -> Outcome[Option[tuple[tuple[gpu.types.GPUTexture, Color], ...]]]:
            return HISTORY[addon].displayed(context).bind(lambda pair: masked(Baseline[browser.baseline], *pair)).map(lambda held: Some(((held[0], tint),))) if browser.difference else Ok(NOTHING)

        return self.browsed(addon, context).bind(shown).or_else_with(_unless_absent)

    @cached_property
    def compare(self) -> ImageComparison:
        """Before frame over the shown image, redrawn on browser change and each stored render."""
        return ImageComparison(key=f"{self.browsing.key}_compare", icon=self.icon, read=lambda addon, _metrics: self.before(addon), kinds=("IMAGE", "RENDER_RESULT"), triggers=self.triggers)

    def triggers(self, addon: Addon) -> tuple[RedrawTrigger, ...]:
        """Returns a refresh per browser field and the stored render signal."""
        return (*((self.browsing, name) for name in property_definitions(Browsing)), HISTORY[addon].changed, HandlerTrigger(ids=(bpy.types.Scene, bpy.types.Image)))

    # --- [COMMANDS]

    def restore_settings(self, call: Call) -> Outcome[OperatorResult]:
        """Apply stored settings to scene."""

        def restored(snapshot: Snapshot, scene: bpy.types.Scene) -> Outcome[OperatorResult]:
            applied_state = snapshot.apply(scene)
            return Finished.of(
                applied_state, unchanged="Scene settings match stored render", reports=(("INFO", f"Restored {len(applied_state.written)} settings, {len(applied_state.skipped)} skipped"),)
            )

        return (
            self
            .chosen(call.addon, call.context)
            .bind(lambda render: combined(HISTORY[call.addon].stored.files(render.key).settings.read(), context_member(call.context, bpy.types.Scene)).outcome)
            .bind(lambda pair: restored(*pair))
        )

    def compare_settings(self, call: Call) -> Outcome[OperatorResult]:
        """Report settings changed since stored render."""

        def noted(edit: Edit[Value, str, str]) -> str:
            match edit:
                case Inserted(key=key):
                    return f"{key} added"
                case Deleted(key=key):
                    return f"{key} removed"
                case Moved(key=key):
                    return f"{key} moved"
                case changed:
                    paths = frozenset(changed.before).union(changed.after)
                    return f"{changed.key} changed {', '.join(sorted(paths))}"

        return (
            self
            .chosen(call.addon, call.context)
            .bind(
                lambda render: (
                    combined(
                        HISTORY[call.addon].stored.files(render.key).settings.read(), context_member(call.context, bpy.types.Scene).bind(lambda scene: Snapshot.capture(scene, owned=call.addon.owns))
                    ).outcome
                )
            )
            .map(lambda snapshots: Finished(reports=tuple(("INFO", noted(edit)) for edit in snapshots[0].tree.diff(snapshots[1].tree)) or (("INFO", "Settings match stored render"),)))
        )

    def open_render(self, call: Call) -> Outcome[OperatorResult]:
        """Show stored render in the image editor."""
        return self.chosen(call.addon, call.context).bind(partial(HISTORY[call.addon].show, call.context)).map(lambda image: Finished(reports=(("INFO", f"Showing {image.name}"),)))

    def measure_difference(self, call: Call) -> Outcome[OperatorResult]:
        """Grade stored render against shown frame."""
        return self.compared(call.addon, call.context).map(
            lambda comparison: Finished(
                reports=(*(("INFO", f"{metric.name} {value:.4g}") for metric, value in comparison.measures.items()), ("INFO", f"{Severity.__name__} {comparison.severity(self.gates).name.lower()}"))
            )
        )

    def find_render(self, call: Call[Finding]) -> Outcome[OperatorResult]:
        """Find a stored render by note, scene, camera, frame, engine, size, date or file, and compare with it."""

        def picked(browser: Browsing) -> Finished:
            browser.picked, browser.baseline = call.properties.render, Baseline.STORED_RENDER.name
            return Finished()

        return self.browsed(call.addon, call.context).map(picked)

    def edit_note(self, call: Call[Noting]) -> Outcome[OperatorResult]:
        """Write stored render note. A render with a note is never removed to make room."""
        return self.chosen(call.addon, call.context).bind(lambda render: HISTORY[call.addon].stored.annotate(render.key, call.properties.note)).map(lambda _: Finished())

    def noted(self, _properties: Noting, _event: bpy.types.Event, addon: Addon) -> Mapping[str, Value]:
        """Seeds the note popup with the chosen render's note."""
        return self.chosen(addon, bpy.context).map(lambda render: {"note": render.note}).default_value({})

    def remove_render(self, call: Call) -> Outcome[OperatorResult]:
        """Delete stored render and files."""
        return self.chosen(call.addon, call.context).bind(lambda render: HISTORY[call.addon].stored.remove((render.key,)).map(lambda _: Finished(reports=(("INFO", f"Removed {render.title}"),))))

    @staticmethod
    def clear_history(call: Call) -> Outcome[OperatorResult]:
        """Delete every stored render, and every other file in the history folder."""
        return HISTORY[call.addon].stored.clear().map(lambda freed: Finished(reports=(("INFO", f"Freed {freed / 10**6:,.0f} MB"),)))

    @staticmethod
    def clearing(call: Call) -> Outcome[str]:
        """Asks before every stored render goes, those with a note included."""
        renders = HISTORY[call.addon].stored.renders
        return Ok(f"Delete {len(renders)} stored renders, {sum(bool(render.note) for render in renders)} of them with a note?")

    @staticmethod
    def open_history_folder(call: Call) -> Outcome[OperatorResult]:
        """Open stored render folder."""
        return make_folder(HISTORY[call.addon].stored.folder).bind(lambda folder: call_operator(bpy.ops.wm.path_open, {"filepath": str(folder)})).map(lambda _: Finished())

    @cached_property
    def commands(self) -> tuple[tuple[Operator | Operator[Noting] | Operator[Finding], ...], ...]:
        """History actions in the order shared by registration and the panel."""
        direct = Operator.of(options=frozenset())
        finding = Operator.of(
            Finding,
            invoke=Popup.search(),
            icon="VIEWZOOM",
            options=frozenset(),
            callbacks=lambda addon: {"render": PropertyCallbacks[Finding](items=lambda _owner, _context: self.listed(addon, lambda render: render.summary))},
        )
        return (
            (finding(self.find_render),),
            (Operator.of()(self.restore_settings), direct(self.compare_settings), direct(self.open_render)),
            (direct(self.measure_difference), Operator.of(Noting, invoke=Popup.dialog(), seed=self.noted, options=frozenset())(self.edit_note)),
            (
                direct(self.remove_render),
                Operator.of(invoke=Popup.confirm(confirm_text="Clear", icon="WARNING", message=self.clearing), options=frozenset())(self.clear_history),
                Operator.of(icon="FILE_FOLDER", options=frozenset())(self.open_history_folder),
            ),
        )

    # --- [SECTIONS]

    @property
    def panel(self) -> Panel:
        """Render History panel: the before frame, its gallery with the chosen render's date and note, the difference tint, and the command groups."""
        return Panel(
            key="render_history",
            items=(
                Layout.grid(Property(DataPath(self.browsing, "baseline"), expand=True), use_property_split=False),
                Property(DataPath(self.browsing, "shown"), draw=icon_view),
                Label(self.described),
                Property(DataPath(self.browsing, "difference")),
                *(Layout(separator("LINE"), Layout.grid(*map(Button, group), align=True)) for group in self.commands),
            ),
            default_closed=True,
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Render history the browser reads."""
        return (HISTORY, BEFORE_TEXTURES)

    def declarations(self, addon: Addon) -> Declarations:
        """Returns the browser, the commands, the compare, and the difference mask."""
        return (
            self.browsing,
            *chain.from_iterable(self.commands),
            self.compare,
            Overlay(area=image_editors(self.compare.shown), read=partial(self.difference, addon), draw=draw_masks, draw_type="POST_VIEW", triggers=self.triggers(addon)),
        )


type Restore = Callable[[], Outcome[None]]
type Original = tuple[Restore, bool]

# --- [OPERATIONS] -----------------------------------------------------------------------


def _unless_absent[T](faults: Faults, /) -> Outcome[Option[T]]:
    """Draws nothing where there is no render to compare, and passes every other fault on."""
    return Ok(NOTHING) if all(fault.reason is Reason.ABSENT for fault in faults) else Error(faults)


def restore_stage(ref: Option[AreaRef], address: int, stage: "rna_enums.SpaceImageRenderStageItems") -> Outcome[None]:
    """Restores the editor that owned the render stage, including an inactive space."""

    def reapply(live: EditorArea) -> Outcome[None]:
        editor = next((space for space in live.area.spaces if space.as_pointer() == address), None)
        return write(editor, {"render_stage": stage}).map(lambda _: live.area.tag_redraw()) if isinstance(editor, bpy.types.SpaceImageEditor) else Ok(None)

    return ref.bind(AreaRef.resolve).map(reapply).default_value(Ok(None))


def restore_view(ref: Option[AreaRef], scene: IdReference[bpy.types.Scene], prior: Snapshot) -> Outcome[None]:
    """Restores the captured view settings and redraws the originating region."""
    return scene.resolve().bind(lambda owner: prior.apply(owner).outcome).map(lambda _: seq.iter(lambda live: live.area.tag_redraw())(ref.bind(AreaRef.resolve).to_list()))


def begin_original(context: bpy.types.Context, travel: Travel) -> Outcome[Original]:
    """Shows the view layer of a render, or an image without look, exposure, gamma, white balance or curves."""

    def entered(at: EditorArea, space: bpy.types.SpaceImageEditor) -> Outcome[Original]:
        ref = at.ref

        def redraw(release: Restore) -> Original:
            at.area.tag_redraw()
            return release, travel.type == "BACK_SLASH"

        if (space.is_render_viewer or space.has_render_stages) and not space.is_property_readonly("render_stage"):
            restore = partial(restore_stage, ref, space.as_pointer(), space.render_stage)
            return write(space, {"render_stage": "LAYERS"}).map(lambda _: redraw(restore))
        if space.image is None:
            return Error(Fault.of(Reason.ABSENT, space, member="image"))

        def neutralized(scene: bpy.types.Scene, prior: Snapshot) -> Outcome[Original]:
            restore = partial(restore_view, ref, IdReference.of(scene), prior)
            return write(scene, NEUTRAL_VIEW).map(lambda _: redraw(restore)).map_error(lambda faults: (faults[0], *faults[1:], *restore().swap().default_value(())))

        def capture(scene: bpy.types.Scene) -> Outcome[Original]:
            return Snapshot.capture(scene, Some(VIEW_DESCRIPTORS), inactive=True).bind(partial(neutralized, scene))

        return context_member(context, bpy.types.Scene).bind(capture)

    return combined(EditorArea.current(context), context_member(context, bpy.types.SpaceImageEditor)).bind(entered)


def handle_original(_context: bpy.types.Context, state: Original, event: bpy.types.Event) -> Outcome[tuple[Original, "rna_enums.OperatorReturnItems"]]:
    """Ends a keyboard hold on release and a button preview on the next click."""
    match state[1], event.type, event.value:
        case (True, "BACK_SLASH", "RELEASE") | (False, "LEFTMOUSE" | "RET", "PRESS"):
            return Ok((state, "FINISHED"))
        case (_, "ESC" | "RIGHTMOUSE", "PRESS") | (_, "WINDOW_DEACTIVATE", _):
            return Ok((state, "CANCELLED"))
        case _:
            return Ok((state, "PASS_THROUGH"))


@Operator.of(condition=IMAGE_SPACE, options=frozenset(), invoke=Modal(begin=begin_original, event=handle_original, release=lambda state: state[0]()))
def hold_original(_call: Call) -> Outcome[OperatorResult]:
    """Show the picture before effects until you click, or while you hold Backslash."""
    return Ok(Finished())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["IMAGE_SPACE", "Baseline", "Browsing", "HistoryBrowser", "Noting", "ReferenceFrame", "hold_original"]
