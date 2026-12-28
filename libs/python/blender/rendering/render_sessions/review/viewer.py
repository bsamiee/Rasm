"""Browse and compare render history in the Image Editor."""

from collections.abc import Callable, Hashable, Mapping
from contextlib import nullcontext
from enum import auto, Enum
from functools import cached_property, partial
from itertools import chain
from typing import Annotated, ClassVar, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.image_data.color.views import viewed
from rasm.image_data.pixels.conversion import editor_view
from rasm.image_data.sources.files import acquired
from rasm.image_data.sources.tags import Tag

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Popup
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, answered, Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.forms import Callbacks
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.definitions import annotated
from rasm.datablocks.rna.enums import enum_items, EnumItem, IconedItem, items_or_none
from rasm.datablocks.rna.paths import rna, RnaPath
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.drawing.overlays import HandlerTrigger, Overlay, RedrawTrigger
from rasm.editors.drawing.textures import TextureCache
from rasm.editors.icons import Icon
from rasm.editors.image_editor.comparison import ImageComparison
from rasm.editors.image_editor.viewers import draw_masks, image_editors, reveal_render, shown_image
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.containers import even, grouped
from rasm.editors.layout.controls import Property
from rasm.editors.layout.galleries import Gallery
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Layout
from rasm.editors.layout.sections import Section
from rasm.editors.layout.text import Label
from rasm.editors.previews import PREVIEWS
from rasm.editors.screens.areas import EditorArea
from rasm.editors.screens.arrangements import EditorState
from rasm.editors.theme import Color, display_color, Metrics
from rasm.rasters.analysis.comparison import Comparison, Metric, Severity, Threshold
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.hashes import ContentHash
from rasm.records.trees import Deleted, Edit, Inserted, Moved
from rasm.render_sessions.capture.frames import CompletedRender
from rasm.render_sessions.review.history import RenderHistory, Renders

# --- [VALUES] ---------------------------------------------------------------------------

BEFORE_TEXTURES: Final = Resource[TextureCache[None]](made=lambda _identity: nullcontext(TextureCache()), renewed=Some(lambda _held: TextureCache()))

# --- [TYPES] ----------------------------------------------------------------------------


class Baseline(Enum):
    """Before frame source: the browsed stored render, or the shown render's view layer ahead of the scene's compositor effects."""

    STORED_RENDER = auto()
    VIEW_LAYER = auto()


class Browsing(bpy.types.PropertyGroup):
    """History browser of one window manager: the before frame source, the stored render drawn as before frame by its key and its gallery, and the difference tint."""

    baseline: Annotated[str, bpy.props.EnumProperty(name="Before Frame", description="Stored render, or the shown render's view layer ahead of scene effects", items=enum_items(Baseline))]
    picked: Annotated[str, bpy.props.StringProperty(name="Stored Render", description="Key of the stored render drawn as before frame", options={"HIDDEN"})]
    shown: Annotated[str, bpy.props.EnumProperty(name="Before", description="Stored render drawn as before frame", items=())]
    difference: Annotated[bool, bpy.props.BoolProperty(name="Difference", description="Tint pixels by perceived difference from the before frame")]


class Noting(bpy.types.PropertyGroup):
    """Note on a stored render."""

    note: Annotated[str, bpy.props.StringProperty(name="Note", description="Stored render note")]


class ReferenceFrame(msgspec.Struct, frozen=True, kw_only=True):
    """Resolved comparison sources, their display formation, and live captions."""

    shown: CompletedRender
    reference: CompletedRender
    stored: ContentHash | None
    projection: DisplayView
    formation: DisplayView
    captions: tuple[str, str]

    @property
    def revision(self) -> Hashable:
        """Identifies the immutable source generations and effective before display."""
        return self.shown, self.reference, self.stored, self.formation

    def formed(self, identity: Identity, shown: ImageFile) -> Outcome[NDArray[numpy.float32]]:
        """Forms the reference for the exact view selected from the shown EXR."""
        eye = option.of_optional(shown.header.get_string_attribute("view")).filter(bool)
        config = self.reference.config
        source = RenderHistory.working(self.reference, raw=True, view=eye) if self.stored is None else RenderHistory.output(identity, self.stored, config, view=eye)
        return source.bind(lambda file: self.formation.form(config, file.rgba(), file.colorspace))


class HistoryBrowser(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render history browsing and before frame selection per window manager."""

    icon: Icon
    view: Callable[[Identity, bpy.types.Scene], Outcome[DisplayView]] = lambda _identity, scene: Ok(viewed(scene))
    gates: tuple[Threshold, ...] = (
        Threshold(metric=Metric.PSNR, advisory=35.0, refuse=30.0),
        Threshold(metric=Metric.NRMSE, advisory=0.05, refuse=0.10),
        Threshold(metric=Metric.SSIM, advisory=0.98, refuse=0.95),
    )
    history: ClassVar[RenderHistory] = RenderHistory()

    # --- [BROWSING]

    @cached_property
    def browsing(self) -> Attachment[Browsing]:
        """Window manager browser, its gallery items the stored renders and its pick read and written through the stored render key."""
        return Attachment(
            key=self.history.key,
            form=Browsing,
            owner=bpy.types.WindowManager,
            callbacks=Some(lambda identity: nullcontext({"shown": Callbacks[Browsing](items=partial(self.listed, identity), get=partial(self.pick, identity), set=partial(self.picking, identity))})),
        )

    def listed(self, identity: Identity, _owner: Browsing, _context: bpy.types.Context | None) -> tuple[IconedItem | EnumItem, *tuple[IconedItem | EnumItem, ...]]:
        """Item rows of the stored renders newest first under their preview tiles, each value fixed per stored render key, the `NONE` row while none is stored."""
        previews = PREVIEWS[identity]
        return items_or_none(
            tuple(
                (identifier, name, description, previews.get(identifier).map(lambda preview: preview.icon_id).default_value(0), value)
                for renders in identity.telemetry.reported(self.history.held)(identity).to_list()
                for names in (renders.names,)
                for identifier, name, description, _, value in enum_items(
                    (entry.value.hex(), f"{names[entry.value]}  {entry.moment.astimezone():%H:%M:%S}", renders.notes.get(entry.value.hex())) for entry in renders.history.past
                )
            )
        )

    def pick(self, identity: Identity, owner: Browsing) -> int:
        """Returns the gallery value of the stored render the browser draws as before frame, the first row's while none is stored."""
        rows = self.listed(identity, owner, None)
        chosen = identity.telemetry.reported(self.history.held)(identity).bind(lambda renders: renders.before(owner.picked))
        return chosen.map(lambda key: next(row[4] for row in rows if row[0] == key.hex())).default_value(rows[0][4])

    def picking(self, identity: Identity, owner: Browsing, value: int) -> None:
        """Picks the stored render of a gallery value."""
        owner.picked = next(row[0] for row in self.listed(identity, owner, None) if row[4] == value)

    def browsed(self, identity: Identity, context: bpy.types.Context) -> Outcome[Browsing]:
        """Returns the window manager's browser."""
        return combined(self.browsing.bound(identity), context_member(context, bpy.types.WindowManager)).map(lambda bound, window_manager: bound.struct(window_manager))

    def chosen(self, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Renders, ContentHash]]:
        """Returns renders and the stored render the browser draws as before frame, absent fault while none is stored."""
        return combined(self.browsed(identity, context), self.history.held(identity)).bind(
            lambda browsed, held: held.before(browsed.picked).map(lambda key: (held, key)).to_result_with(partial(Fault.of, Reason.ABSENT, self.history.record(identity).path, member="stored render"))
        )

    def caption(self, identity: Identity, context: bpy.types.Context) -> Outcome[str]:
        """Returns the shown render's history name, or the image's own for one the history holds no entry of."""
        image = context_member(context, bpy.types.SpaceImageEditor).bind(lambda space: shown_image(space).to_result_with(partial(Fault.of, Reason.ABSENT, space, member="image")))
        return combined(image, self.history.held(identity)).map(
            lambda shown, held: self.history.shown(identity, context).bind(lambda key: option.of_optional(held.names.get(key))).default_value(shown.name)
        )

    def note(self, identity: Identity, context: bpy.types.Context) -> tuple[str, ...]:
        """Returns the picked stored render's note, none while it holds none."""
        return tuple(self.chosen(identity, context).to_option().bind(lambda pair: option.of_optional(pair[0].notes.get(pair[1].hex()))).filter(bool).to_list())

    # --- [FRAMES]

    def read(self, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Image, ImageFile, CompletedRender]]:
        """Reads the shown stored render and its scene-linear pixels."""
        return self.history.selected(identity, context).bind(lambda held: self.history.working(held[1]).map(lambda file: (held[0], file, held[1])))

    def reference(self, identity: Identity, context: bpy.types.Context, baseline: Baseline, image: bpy.types.Image, shown: CompletedRender) -> Outcome[ReferenceFrame]:
        """Resolves the before source and both display views without decoding pixels."""
        config = shown.config
        projection = editor_view(context, image, config)
        caption = self.caption(identity, context)

        def selected(chosen: tuple[Renders, ContentHash]) -> Outcome[tuple[CompletedRender, ContentHash, str]]:
            renders, key = chosen
            return self.history.completed(identity, key, config).map(lambda frame: (frame, key, renders.names[key]))

        def stored(source: tuple[CompletedRender, ContentHash, str], title: str, display: DisplayView) -> ReferenceFrame:
            frame, key, name = source
            return ReferenceFrame(shown=shown, reference=frame, stored=key, projection=display, formation=display, captions=(name, title))

        def raw(formation: DisplayView, title: str, display: DisplayView) -> ReferenceFrame:
            return ReferenceFrame(shown=shown, reference=shown, stored=None, projection=display, formation=formation, captions=("Before effects", title))

        match baseline:
            case Baseline.STORED_RENDER:
                return combined(self.chosen(identity, context).bind(selected), caption, projection).map(stored)
            case Baseline.VIEW_LAYER:
                return combined(context_member(context, bpy.types.Scene).bind(partial(self.view, identity)), caption, projection).map(raw)

    def side(
        self, identity: Identity, context: bpy.types.Context, baseline: Baseline, shown: tuple[bpy.types.Image, ImageFile, CompletedRender]
    ) -> Outcome[tuple[NDArray[numpy.float32], str, str, DisplayView]]:
        """Returns the formed baseline with captions and the shown buffer's color view."""
        image, file, completed = shown

        def prepared(reference: ReferenceFrame) -> Outcome[tuple[NDArray[numpy.float32], str, str, DisplayView]]:
            return reference.formed(identity, file).map(lambda plane: (plane, *reference.captions, reference.projection))

        return self.reference(identity, context, baseline, image, completed).bind(prepared)

    def before(self, identity: Identity) -> Outcome[Option[tuple[gpu.types.GPUTexture, tuple[str, str]]]]:
        """Reuses the before texture until its source or effective viewing transform changes."""
        context, textures = bpy.context, BEFORE_TEXTURES[identity]

        def picture(reference: ReferenceFrame) -> Outcome[Option[tuple[gpu.types.GPUTexture, tuple[str, str]]]]:
            revision = reference.revision

            def prepare() -> Outcome[tuple[gpu.types.GPUTexture, None]]:
                return self.history.working(reference.shown).bind(partial(reference.formed, identity)).bind(lambda pixels: textures.stored(revision, pixels, 4, frozenset(), metadata=None))

            return textures.shown(revision).map(Ok).default_with(prepare).map(lambda held: Some((held[0], reference.captions)))

        def source(browser: Browsing, shown: tuple[bpy.types.Image, CompletedRender]) -> Outcome[ReferenceFrame]:
            return self.reference(identity, context, Baseline[browser.baseline], *shown)

        return (
            combined(self.browsed(identity, context), self.history.displayed(identity, context))
            .bind(source)
            .bind(picture)
            .or_else_with(lambda faults: Ok(NOTHING) if all(fault.reason is Reason.ABSENT for fault in faults) else Error(faults))
        )

    def compared(self, identity: Identity, context: bpy.types.Context) -> Outcome[Comparison]:
        """Compares the browser's before frame with the shown buffer through the selected OCIO viewing pipeline."""
        return combined(self.browsed(identity, context), self.read(identity, context)).bind(lambda browsed, frame: self.measured(identity, context, Baseline[browsed.baseline], frame))

    def measured(self, identity: Identity, context: bpy.types.Context, baseline: Baseline, shown: tuple[bpy.types.Image, ImageFile, CompletedRender]) -> Outcome[Comparison]:
        """Compares the shown frame with its baseline in the editor's display encoding."""
        config = PyOpenColorIO.GetCurrentConfig()

        def compared(side: tuple[NDArray[numpy.float32], str, str, DisplayView]) -> Outcome[Comparison]:
            before, _, _, view = side
            output = view.display_colorspace(config).or_else_with(lambda: view.colorspace(config).filter(lambda space: not space.isData()))
            colorspace = output.to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName() or config, member=f"{view.display}/{view.view}"))
            return combined(view.form(config, shown[1].rgba(), shown[1].colorspace), colorspace).bind(
                lambda form, colorspace: Comparison.of(before, form, config, colorspace.getName(), data_range=1.0)
            )

        return self.side(identity, context, baseline, shown).bind(compared)

    def difference(self, identity: Identity, metrics: Metrics) -> Outcome[Option[tuple[tuple[gpu.types.GPUTexture, Color], ...]]]:
        """Returns the perceptual difference tint in the theme's error text color while difference shows, measured once per pair of renders and view."""
        tint = display_color(metrics.preferences.themes[0].info.info_error_text)
        context, textures = bpy.context, BEFORE_TEXTURES[identity]

        def masked(baseline: Baseline, image: bpy.types.Image, frame: CompletedRender) -> Outcome[tuple[gpu.types.GPUTexture, None]]:
            def measured(key: Hashable) -> Outcome[tuple[gpu.types.GPUTexture, None]]:
                return (
                    self.history
                    .working(frame)
                    .bind(lambda file: self.measured(identity, context, baseline, (image, file, frame)))
                    .map(lambda comparison: comparison.perceptual[..., :1])
                    .bind(lambda plane: textures.stored(key, numpy.broadcast_to(plane, (*plane.shape[:2], 4)), 4, frozenset(), metadata=None))
                )

            return (
                self
                .reference(identity, context, baseline, image, frame)
                .map(lambda reference: (Comparison, reference.revision, reference.projection))
                .bind(lambda key: textures.shown(key).map(Ok).default_with(lambda: measured(key)))
            )

        def shown(browser: Browsing) -> Outcome[Option[tuple[tuple[gpu.types.GPUTexture, Color], ...]]]:
            return (
                self.history.displayed(identity, context).bind(lambda pair: masked(Baseline[browser.baseline], *pair)).map(lambda held: Some(((held[0], tint),))) if browser.difference else Ok(NOTHING)
            )

        return self.browsed(identity, context).bind(shown)

    @cached_property
    def compare(self) -> ImageComparison:
        """Before frame over the shown image, redrawn on browser change and each stored render."""
        return ImageComparison(key=f"{self.history.key}_compare", icon=self.icon, read=lambda identity, _metrics: self.before(identity), kinds=("IMAGE", "RENDER_RESULT"), triggers=self.triggers)

    def triggers(self, identity: Identity) -> tuple[RedrawTrigger, ...]:
        """Returns a refresh per browser field and the stored render signal."""
        return (*((self.browsing, name) for name in annotated(Browsing)), RenderHistory.signal[identity], HandlerTrigger(ids=(bpy.types.Scene, bpy.types.Image)))

    # --- [COMMANDS]

    def revised(self, call: Call[Noting] | Call[Empty], change: Callable[[Renders, ContentHash], Renders]) -> Outcome[Answer]:
        """Writes the picked render's change to the stored renders, then fires the compare signal."""
        identity = call.identity
        return self.chosen(identity, call.context).bind(lambda pair: self.history.kept(identity, pair[0], change(*pair))).map(lambda _: Done())

    def restore_settings(self, call: Call[Empty]) -> Outcome[Answer]:
        """Apply stored settings to scene."""

        def restored(snapshot: Snapshot, scene: bpy.types.Scene) -> Outcome[Answer]:
            applied_state = snapshot.apply(scene)
            return answered(applied_state, "Scene settings match stored render", (("INFO", f"Restored {len(applied_state.written)} settings, {len(applied_state.skipped)} skipped"),))

        return (
            self
            .chosen(call.identity, call.context)
            .bind(lambda pair: combined(self.history.snapshot(call.identity, pair[1]).read(), context_member(call.context, bpy.types.Scene)).outcome)
            .bind(lambda pair: restored(*pair))
        )

    def compare_settings(self, call: Call[Empty]) -> Outcome[Answer]:
        """Report settings changed since stored render."""

        def noted(edit: Edit[Value, RnaPath, RnaPath]) -> str:
            match edit:
                case Inserted(key=key):
                    return f"{rna(key)} added"
                case Deleted(key=key):
                    return f"{rna(key)} removed"
                case Moved(key=key):
                    return f"{rna(key)} moved"
                case changed:
                    paths = frozenset(changed.before).union(changed.after)
                    return f"{rna(changed.key)} changed {', '.join(sorted(map(rna, paths)))}"

        return (
            self
            .chosen(call.identity, call.context)
            .bind(
                lambda pair: (
                    combined(
                        self.history.snapshot(call.identity, pair[1]).read(), context_member(call.context, bpy.types.Scene).bind(lambda scene: Snapshot.capture(scene, owned=call.identity.owns))
                    ).outcome
                )
            )
            .map(lambda snapshots: Done(notes=tuple(("INFO", noted(edit)) for edit in snapshots[0].tree.diff(snapshots[1].tree)) or (("INFO", "Settings match stored render"),)))
        )

    def open_render(self, call: Call[Empty]) -> Outcome[Answer]:
        """Show stored render in the image editor."""
        config = PyOpenColorIO.GetCurrentConfig()

        def opened(found: tuple[Renders, ContentHash]) -> Outcome[bpy.types.Image]:
            renders, key = found
            space = option.of_optional(renders.origins.get(key.hex())).map(lambda origin: origin[0])
            tag = Tag(
                space=space,
                view_as_render=Some(
                    space
                    .bind(lambda name: option.of_optional(config.getColorSpace(name)))
                    .filter(lambda color: not color.isData())
                    .filter(lambda color: color.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE)
                    .is_some()
                ),
            )
            return self.history.stored.acquire(call.identity.manifest.id, lambda: acquired(str(self.history.frame(call.identity, key)), tag, Ok), content=Some(key))

        def shown(image: bpy.types.Image) -> Outcome[Answer]:
            context = call.context
            editor = context_member(context, bpy.types.SpaceImageEditor).bind(lambda _: EditorArea.current(context)).or_else_with(lambda _: reveal_render(context))
            return (
                combined(EditorState.of(bpy.types.SpaceImageEditor, {("image",): IdName.of(image)}), editor).bind(EditorState.applied).map(lambda _: Done(notes=(("INFO", f"Showing {image.name}"),)))
            )

        return self.chosen(call.identity, call.context).bind(opened).bind(shown)

    def measure_difference(self, call: Call[Empty]) -> Outcome[Answer]:
        """Grade stored render against shown frame."""
        return self.compared(call.identity, call.context).map(
            lambda comparison: Done(
                notes=(*(("INFO", f"{metric.name} {value:.4g}") for metric, value in comparison.measures.items()), ("INFO", f"{Severity.__name__} {comparison.severity(self.gates).name.lower()}"))
            )
        )

    def edit_note(self, call: Call[Noting]) -> Outcome[Answer]:
        """Write stored render note."""
        return self.revised(call, lambda renders, key: msgspec.structs.replace(renders, notes={**renders.notes, key.hex(): call.properties.note}))

    def noted(self, _properties: Noting, _event: bpy.types.Event, identity: Identity) -> Mapping[str, Value]:
        """Seeds the note popup with the picked stored render's note."""
        return dict(zip(("note",), self.note(identity, bpy.context), strict=False))

    def remove_render(self, call: Call[Empty]) -> Outcome[Answer]:
        """Delete stored render and files."""
        return self.revised(call, lambda renders, key: msgspec.structs.replace(renders, history=renders.history.remove(key)))

    def clear_history(self, call: Call[Empty]) -> Outcome[Answer]:
        """Delete every stored render."""
        identity = call.identity
        return self.history.held(identity).bind(lambda renders: self.history.kept(identity, renders, Renders())).map(lambda _: Done())

    def open_history_folder(self, call: Call[Empty]) -> Outcome[Answer]:
        """Open stored render folder."""
        return call_operator(bpy.ops.wm.path_open, {"filepath": str(self.history.folder(call.identity))}).map(lambda _: Done())

    @cached_property
    def commands(self) -> tuple[tuple[Operator[Empty] | Operator[Noting], ...], ...]:
        """History actions in the order shared by registration and the panel."""
        direct = Operator.of(Empty, options=frozenset())
        return (
            (Operator.of(Empty)(self.restore_settings), direct(self.compare_settings), direct(self.open_render)),
            (direct(self.measure_difference), Operator.of(Noting, invoke=Some(Popup.dialog()), seed=Some(self.noted), options=frozenset())(self.edit_note)),
            (
                direct(self.remove_render),
                Operator.of(Empty, invoke=Some(Popup[Empty].confirm(confirm_text="Clear", icon="WARNING")), options=frozenset())(self.clear_history),
                Operator.of(Empty, icon=Some("FILE_FOLDER"), options=frozenset())(self.open_history_folder),
            ),
        )

    # --- [SECTIONS]

    def section(self) -> Section:
        """Returns the Render History section: the before frame source, the gallery, the picked render's note, the difference tint, and the command groups."""
        return Section(
            key="render_history",
            rows=(
                Layout(rows=(Property(target=Member(root=self.browsing, path=("baseline",)), keywords={"expand": True}),), container=Some(even)),
                Gallery(target=Member(root=self.browsing, path=("shown",))),
                Layout(builder=Some(lambda identity: Ok((Label(text=partial(self.note, identity)),)))),
                Property(target=Member(root=self.browsing, path=("difference",))),
                *(Layout(rows=tuple(OperatorButton(target=command) for command in group), container=Some(grouped)) for group in self.commands),
            ),
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Render history the browser reads."""
        return (self.history, BEFORE_TEXTURES)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the browser, the commands, the compare, and the difference mask."""
        return (
            self.browsing,
            *chain.from_iterable(self.commands),
            self.compare,
            Overlay(area=image_editors(self.compare.shown), read=partial(self.difference, identity), draw=draw_masks, draw_type="POST_VIEW", triggers=self.triggers(identity)),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Baseline", "Browsing", "HistoryBrowser", "Noting", "ReferenceFrame"]
