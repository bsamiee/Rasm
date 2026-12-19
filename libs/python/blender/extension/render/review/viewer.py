"""Blender 5.4 Render Viewer browsing, render history comparison, difference overlays, and reference chart editing."""

from collections.abc import Callable, Mapping
from contextlib import nullcontext
from enum import auto, Enum
from functools import cached_property, partial, update_wrapper
import math
from typing import Annotated, ClassVar, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.analysis.comparison import Comparison, Metric, Severity, Threshold
from rasm.imaging.color.calibration import ChartPlacement, Clipped, Finding, PublishedChart, Reversed, Skewed, Wide
from rasm.imaging.color.processors import converted_image, DisplayView
from rasm.imaging.files.buffers import applied, rgba
from rasm.imaging.files.images import ImageFile
from rasm.imaging.geometry.frames import Quad, StMap
from rasm.imaging.geometry.panoramas import PanoramaView
from rasm.records import accumulated, combined, content_hash, ContentHash, Deleted, diff, Edit, Fault, Inserted, joined, Moved, Outcome, paired, Reason

from ...commands.invocations import Popup
from ...commands.operators import Answer, answered, Call, called, Done, Empty, Invoke, Operator, Placement, Unchanged
from ...data.ids.ids import IdName
from ...data.ids.images import loaded, Tag
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, Declaration
from ...data.rna.descriptors import Value, written
from ...data.rna.paths import rna, RnaPath, root_in, rooted
from ...data.rna.properties import annotated, Callbacks, choices, enum_choices, EnumItem, IconedItem, offered
from ...data.rna.snapshots import Snapshot
from ...nodes.graph import Generated
from ...settings.attachments import Attached, Attachment
from ...ui.drawing.handlers import HandlerRefresh, Refresh
from ...ui.elements.gizmos import Gizmo, GizmoGroup
from ...ui.images.compare import CompareView
from ...ui.images.views import active_render_image, coverage, displayed_aspect, framed, FrameQuad, FrameRegion, HANDLE, Masks, overlaid, revealed
from ...ui.layout.members import Member
from ...ui.layout.rows import even, grouped, Label, Layout, OperatorButton, Property, RowContent
from ...ui.layout.sections import Section
from ...ui.layout.templates import Gallery
from ...ui.resources.icons import Icon
from ...ui.resources.previews import PREVIEWS, Texture, uploaded
from ...ui.resources.theme import Color, display_color, Metrics
from ...ui.screens.areas import EditorState, render_viewer, RenderViewerState
from ..color.buffers import editor_view, viewing_processor
from ..color.spaces import viewed
from ..outputs.results import CompletedRender
from .history import RenderHistory, Renders
from .scopes import ChartImage, Charting, Need, PlacedChart

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Baseline(Enum):
    """Before frame source: the browsed stored render, or the shown render's view layer ahead of the scene's compositor effects."""

    STORED_RENDER = auto()
    VIEW_LAYER = auto()


class Mirror(Enum):
    """Patch order mirror axis, valued by its corner permutation in `Quad` corner order."""

    HORIZONTAL = (1, 0, 3, 2)
    VERTICAL = (3, 2, 1, 0)


# --- [MODELS] ---------------------------------------------------------------------------


class Browsing(bpy.types.PropertyGroup):
    """History browser of one window manager: the before frame source, the stored render drawn as before frame by its key and its gallery, and the difference tint."""

    baseline: Annotated[str, bpy.props.EnumProperty(name="Before Frame", description="Stored render, or the shown render's view layer ahead of scene effects", items=enum_choices(Baseline))]
    picked: Annotated[str, bpy.props.StringProperty(name="Stored Render", description="Key of the stored render drawn as before frame", options={"HIDDEN"})]
    shown: Annotated[str, bpy.props.EnumProperty(name="Before", description="Stored render drawn as before frame", items=())]
    difference: Annotated[bool, bpy.props.BoolProperty(name="Difference", description="Tint pixels by perceived difference from the before frame")]


class Noting(bpy.types.PropertyGroup):
    """Note on a stored render."""

    note: Annotated[str, bpy.props.StringProperty(name="Note", description="Stored render note")]


class ChartFraming(bpy.types.PropertyGroup):
    """Share of the view width a framed chart spans."""

    share: Annotated[float, bpy.props.FloatProperty(name="Share", description="View width chart spans", subtype="FACTOR", min=0.01, max=1.0, default=0.5)]


class Flipping(bpy.types.PropertyGroup):
    """Flip axis."""

    mirror: Annotated[str, bpy.props.EnumProperty(name="Mirror", description="Patch order mirror axis", items=enum_choices(Mirror))]


# --- [OPERATIONS] -----------------------------------------------------------------------


def render_viewer_state(context: bpy.types.Context) -> Option[RenderViewerState]:
    """Returns Blender 5.4 Render Viewer state when `context` holds a `SpaceImageEditor` acting as a Render Viewer."""
    return root_in(bpy.types.SpaceImageEditor, context).bind(render_viewer)


def viewer_image(context: bpy.types.Context) -> Option[bpy.types.Image]:
    """Resolves the image shown in `context`'s image editor using 5.4 `Scene.render_image` / `Scene.viewer_image` before `space.image`."""
    return root_in(bpy.types.SpaceImageEditor, context).bind(
        lambda space: root_in(bpy.types.Scene, context).bind(lambda scene: active_render_image(scene, space)).or_else_with(lambda: option.of_optional(space.image))
    )


def active_viewer_slot(context: bpy.types.Context) -> Option[str]:
    """Returns the native 5.4 `SpaceImageEditor.render_slot` name for a Render Viewer context, Nothing outside one."""
    return render_viewer_state(context).map(lambda state: state.render_slot).filter(bool)


# --- [SERVICES] -------------------------------------------------------------------------


class HistoryBrowser(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render history browsed per window manager, its picked render compared as a before frame through cached OCIO viewing processors."""

    # --- [STATE]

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
        return offered(
            tuple(
                (identifier, name, description, previews.get(identifier).map(lambda preview: preview.icon_id).default_value(0), value)
                for renders in identity.telemetry.reported(self.history.held)(identity).to_list()
                for names in (renders.names,)
                for identifier, name, description, _, value in choices(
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
        return combined(lambda bound, window_manager: bound.struct(window_manager), self.browsing.bound(identity), rooted(bpy.types.WindowManager, context))

    def chosen(self, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Renders, ContentHash]]:
        """Returns renders and the stored render the browser draws as before frame, absent fault while none is stored."""
        return joined(
            lambda browsed, held: held.before(browsed.picked).map(lambda key: (held, key)).to_result_with(partial(Fault.of, Reason.ABSENT, self.history.record(identity).path, member="stored render")),
            self.browsed(identity, context),
            self.history.held(identity),
        )

    def caption(self, identity: Identity, context: bpy.types.Context) -> Outcome[str]:
        """Returns the shown frame's history name, the image's own name for a frame the history holds no entry of."""
        image = rooted(bpy.types.SpaceImageEditor, context).bind(lambda space: viewer_image(context).to_result_with(partial(Fault.of, Reason.ABSENT, space, member="image")))
        return combined(
            lambda shown, held: self.history.stored.marked(identity, shown).bind(lambda mark: mark.content).bind(lambda key: option.of_optional(held.names.get(key))).default_value(shown.name),
            image,
            self.history.held(identity),
        )

    def note(self, identity: Identity, context: bpy.types.Context) -> tuple[str, ...]:
        """Returns the picked stored render's note, none while it holds none."""
        return tuple(self.chosen(identity, context).to_option().bind(lambda pair: option.of_optional(pair[0].notes.get(pair[1].hex()))).filter(bool).to_list())

    # --- [FRAMES]

    def read(self, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Image, ImageFile, CompletedRender]]:
        """Reads the explicitly opened history image from its owned immutable file and frozen encoding."""
        config = PyOpenColorIO.GetCurrentConfig()
        return joined(
            lambda space_image_editor, selected: joined(
                lambda frame, encoding: converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, frame, source=encoding), selected.read(), selected.encoding
            ).bind(lambda file: viewer_image(context).map(lambda image: (image, file, selected)).to_result_with(partial(Fault.of, Reason.ABSENT, space_image_editor, member="image"))),
            rooted(bpy.types.SpaceImageEditor, context),
            self.history.selected(identity, context),
        )

    def side(
        self, identity: Identity, context: bpy.types.Context, baseline: Baseline, shown: tuple[bpy.types.Image, ImageFile, CompletedRender]
    ) -> Outcome[tuple[NDArray[numpy.float32], str, str, DisplayView]]:
        """Returns the projected baseline and the selected OCIO view forming the shown buffer using cached CPU processors."""
        config = PyOpenColorIO.GetCurrentConfig()
        view = Some(shown[1].header.get_string_attribute("view")).filter(bool)
        projection = editor_view(context, shown[0], config)

        match baseline:
            case Baseline.STORED_RENDER:
                return joined(
                    lambda chosen, caption, projection: self.history.output(identity, chosen[1], config, view=view).bind(
                        lambda file: viewing_processor(config, projection, working=file.colorspace).map(lambda cpu: (applied(cpu, rgba(file.pixels)), chosen[0].names[chosen[1]], caption, projection))
                    ),
                    self.chosen(identity, context),
                    self.caption(identity, context),
                    projection,
                )
            case Baseline.VIEW_LAYER:
                formation = rooted(bpy.types.Scene, context).bind(partial(self.view, identity))
                return joined(
                    lambda source, formation, caption, projection: (
                        converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, source[0], source=source[1])
                        .bind(lambda file: viewing_processor(config, formation, working=file.colorspace).map(lambda cpu: applied(cpu, rgba(file.pixels))))
                        .map(lambda plane: (plane, "Before effects", caption, projection))
                    ),
                    paired(shown[2].source(view=view), shown[2].source_encoding),
                    formation,
                    self.caption(identity, context),
                    projection,
                )

    def before(self, identity: Identity) -> Outcome[Option[Texture[tuple[str, str]]]]:
        """Returns the before frame of the browser's baseline, `Nothing` while it holds no frame."""
        return (
            self
            .read(identity, bpy.context)
            .bind(
                lambda shown: (
                    self
                    .browsed(identity, bpy.context)
                    .bind(lambda browser: self.side(identity, bpy.context, Baseline[browser.baseline], shown))
                    .bind(lambda side: uploaded(side[0]).map(lambda texture: (texture, (side[1], side[2]))))
                )
            )
            .map(Some[Texture[tuple[str, str]]])
            .or_else_with(lambda faults: Ok(NOTHING) if all(fault.reason is Reason.ABSENT for fault in faults) else Error(faults))
        )

    def compared(self, identity: Identity, context: bpy.types.Context) -> Outcome[Comparison]:
        """Compares the browser's before frame with the shown buffer through the selected OCIO viewing pipeline."""
        return joined(lambda browsed, frame: self.measured(identity, context, Baseline[browsed.baseline], frame), self.browsed(identity, context), self.read(identity, context))

    def measured(self, identity: Identity, context: bpy.types.Context, baseline: Baseline, shown: tuple[bpy.types.Image, ImageFile, CompletedRender]) -> Outcome[Comparison]:
        """Compares the shown frame with its baseline in the editor's display encoding using cached OCIO CPU processors."""
        config = PyOpenColorIO.GetCurrentConfig()

        def compared(side: tuple[NDArray[numpy.float32], str, str, DisplayView]) -> Outcome[Comparison]:
            before, _, _, view = side
            output = view.display_colorspace(config).or_else_with(lambda: view.colorspace(config).filter(lambda space: not space.isData()))
            colorspace = output.to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName() or config, member=f"{view.display}/{view.view}"))
            return joined(
                lambda form, colorspace: Comparison.of(before, form, config, colorspace.getName(), data_range=1.0),
                viewing_processor(config, view, working=shown[1].colorspace).map(lambda cpu: applied(cpu, rgba(shown[1].pixels))),
                colorspace,
            )

        return self.side(identity, context, baseline, shown).bind(compared)

    def difference(self, identity: Identity, metrics: Metrics) -> Outcome[Option[tuple[Texture[Color], ...]]]:
        """Returns the perceptual difference tint in the theme's error text color while difference shows."""
        tint = display_color(metrics.preferences.themes[0].info.info_error_text)
        return self.browsed(identity, bpy.context).bind(
            lambda browser: (
                self.read(identity, bpy.context).bind(
                    lambda shown: (
                        self
                        .measured(identity, bpy.context, Baseline[browser.baseline], shown)
                        .bind(lambda comparison: coverage(comparison.perceptual[..., 0]))
                        .map(lambda texture: Some(((texture, tint),)))
                    )
                )
                if browser.difference
                else Ok(NOTHING)
            )
        )

    @cached_property
    def compare(self) -> CompareView:
        """Before frame over the shown image, redrawn on browser change and each stored render."""
        return CompareView(key=f"{self.history.key}_compare", icon=self.icon, read=lambda identity, _metrics: self.before(identity), kinds=("IMAGE",), refreshes=self.refreshes)

    def refreshes(self, identity: Identity) -> tuple[Refresh, ...]:
        """Returns a refresh per browser field and the stored render signal."""
        return (
            *((self.browsing, name) for name in annotated(Browsing)),
            RenderHistory.signal[identity],
            HandlerRefresh(handlers=bpy.app.handlers.depsgraph_update_post, ids=(bpy.types.Scene, bpy.types.Image)),
        )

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
            .bind(lambda pair: paired(self.history.snapshot(call.identity, pair[1]).read(), rooted(bpy.types.Scene, call.context)))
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
                lambda pair: paired(self.history.snapshot(call.identity, pair[1]).read(), rooted(bpy.types.Scene, call.context).bind(lambda scene: Snapshot.capture(scene, owned=call.identity.owns)))
            )
            .map(lambda snapshots: Done(notes=tuple(("INFO", noted(edit)) for edit in diff(snapshots[0].tree, snapshots[1].tree)) or (("INFO", "Settings match stored render"),)))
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
            return self.history.stored.made(
                call.identity, lambda: loaded(str(self.history.frame(call.identity, key)), Tag()), filled=lambda image: tag.applied(image).map(lambda _: image), content=Some(key)
            )

        def shown(image: bpy.types.Image) -> Outcome[Answer]:
            return revealed(call.context).bind(
                lambda located: (
                    EditorState
                    .of(bpy.types.SpaceImageEditor, {("image",): IdName.of(image)})
                    .bind(lambda state: state.applied(located))
                    .map(lambda _: Done(notes=(("INFO", f"Showing {image.name}"),)))
                )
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
        return called(bpy.ops.wm.path_open, {"filepath": str(self.history.folder(call.identity))}).map(lambda _: Done())

    @cached_property
    def restoring(self) -> Operator[Empty]:
        """Command applying the picked render's settings."""
        return Operator.of(Empty)(self.restore_settings)

    @cached_property
    def diffing(self) -> Operator[Empty]:
        """Command reporting the settings changed since the picked render."""
        return Operator.of(Empty, options=frozenset())(self.compare_settings)

    @cached_property
    def opening(self) -> Operator[Empty]:
        """Command showing the picked render."""
        return Operator.of(Empty, options=frozenset())(self.open_render)

    @cached_property
    def measuring(self) -> Operator[Empty]:
        """Command grading the before frame against the shown frame."""
        return Operator.of(Empty, options=frozenset())(self.measure_difference)

    @cached_property
    def noting(self) -> Operator[Noting]:
        """Command writing the picked render's note through a dialog seeded with it."""
        return Operator.of(Noting, invoke=Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog))), seed=Some(self.noted), options=frozenset())(self.edit_note)

    @cached_property
    def removing(self) -> Operator[Empty]:
        """Command deleting the picked render."""
        return Operator.of(Empty, options=frozenset())(self.remove_render)

    @cached_property
    def clearing(self) -> Operator[Empty]:
        """Command deleting every stored render after a confirmation."""
        return Operator.of(Empty, invoke=Some(Popup[Empty](partial(bpy.types.WindowManager.invoke_confirm, confirm_text="Clear", icon="WARNING"))), options=frozenset())(self.clear_history)

    @cached_property
    def revealing(self) -> Operator[Empty]:
        """Command opening the history folder."""
        return Operator.of(Empty, options=frozenset())(self.open_history_folder)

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
                Layout(rows=tuple(OperatorButton(target=command) for command in (self.restoring, self.diffing, self.opening)), container=Some(grouped)),
                Layout(rows=(OperatorButton(target=self.measuring), OperatorButton(target=self.noting)), container=Some(grouped)),
                Layout(rows=(OperatorButton(target=self.removing), OperatorButton(target=self.clearing), OperatorButton(target=self.revealing, icon=Some("FILE_FOLDER"))), container=Some(grouped)),
            ),
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Render history the browser reads."""
        return (self.history,)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the browser, the commands, the compare, and the difference mask."""
        return (
            self.browsing,
            self.restoring,
            self.diffing,
            self.opening,
            self.measuring,
            self.noting,
            self.removing,
            self.clearing,
            self.revealing,
            self.compare,
            overlaid(Masks(read=partial(self.difference, identity)), self.compare.shown, self.refreshes(identity)),
        )


class ChartEditing(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Commands, corner cage, and flip buttons over the shown image's chart, the buttons drawn under the `horizontal` and `vertical` glyphs."""

    # --- [STATE]

    horizontal: Icon
    vertical: Icon
    charting: ClassVar[Charting] = Charting()

    # --- [COMMANDS]

    def located(self, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Image, PlacedChart, Attached[ChartImage]]]:
        """Returns the shown image, its drawn chart, and the chart attachment, absent fault while the editor shows no charted image."""
        return (
            self.charting
            .charted(identity, context)
            .map(lambda found: found.map(lambda chart: chart[:3]))
            .bind(lambda found: found.to_result_with(partial(Fault.of, Reason.ABSENT, context.area, member=identity.identifier(self.charting.charts.key))))
        )

    def edited[T: bpy.types.PropertyGroup](self, change: Callable[[Call[T], bpy.types.Image, PlacedChart], Outcome[PlacedChart]], call: Call[T]) -> Outcome[Answer]:
        """Writes the shown chart's change, unchanged while the change keeps it."""

        def kept(image: bpy.types.Image, record: PlacedChart, chart: Attached[ChartImage]) -> Outcome[Answer]:
            return change(call, image, record).bind(
                lambda revised: Ok(Unchanged(reason=f"{image.name} chart unchanged")) if revised == record else self.charting.placed.write(chart.struct(image), revised).map(lambda _: Done())
            )

        return self.located(call.identity, call.context).bind(lambda found: kept(*found))

    def moved[T: bpy.types.PropertyGroup](self, move: Callable[[Call[T], NDArray[numpy.float64]], Outcome[NDArray[numpy.float64]]], call: Call[T]) -> Outcome[Answer]:
        """Writes the shown chart's corners as a move places them in its alignment frame."""
        return self.edited(
            lambda each, image, record: record.placement.aligned.bind(
                lambda aligned: (
                    aligned
                    .to_result_with(lambda: Fault.of(Need.PLACED, image.name))
                    .bind(lambda homography: move(each, homography.quad.samples))
                    .map(lambda samples: record.positioned(record.placement.realigned(Quad.of(samples))))
                )
            ),
            call,
        )

    def place_chart(self, call: Call[Empty]) -> Outcome[Answer]:
        """Place a square-cell chart at shown image center."""

        def placed(images: tuple[bpy.types.Image, bpy.types.Image], chart: Attached[ChartImage], ratio: float) -> Outcome[None]:
            image, shown = images
            chosen = PublishedChart[chart.struct(image).chart]
            placement = (
                Ok(self.charting.centered(chosen, ratio))
                if image == shown
                else self.charting
                .kept(chart, image)
                .bind(lambda kept: kept.to_result_with(partial(Fault.of, Need.PLACED, image.name)))
                .map(lambda kept: self.charting.centered(chosen, ratio, kept.placement.panorama))
            )
            return placement.bind(lambda held: self.charting.placed.write(chart.struct(image), PlacedChart(placement=held)))

        images = self.charting.shown(call.identity, call.context).to_result_with(partial(Fault.of, Reason.ABSENT, call.context.space_data, member="image"))
        return joined(placed, images, self.charting.charts.bound(call.identity), displayed_aspect(call.context)).map(lambda _: Done())

    def sample_chart(self, call: Call[Empty]) -> Outcome[Answer]:
        """Measure each patch's mean color, reporting the chart's placement findings."""
        config = PyOpenColorIO.GetCurrentConfig()

        def described(finding: Finding, chart: PublishedChart) -> str:
            match finding:
                case Reversed():
                    return "Chart reads reversed"
                case Skewed(narrowest=narrowest, widest=widest):
                    return f"Corner angles run {math.degrees(narrowest):.0f} to {math.degrees(widest):.0f} degrees"
                case Wide(field_of_view=field_of_view):
                    return f"View spans {math.degrees(field_of_view):.0f} degrees"
                case Clipped(patches=patches):
                    names = chart.checker.patches
                    return f"Patches {', '.join(names[index] for index in patches)} leave image"

        def kept(image: bpy.types.Image, record: PlacedChart, chart: Attached[ChartImage], file: ImageFile) -> Outcome[Answer]:
            means = record.placement.means(file.pixels).bind(lambda found: found.to_result_with(lambda: Fault.of(Need.PLACED, image.name)))
            return joined(
                lambda means, notes: self.charting.placed.write(chart.struct(image), msgspec.structs.replace(record, samples=means[1], colorspace=file.colorspace)).map(
                    lambda _: Done(notes=(("INFO", f"Sampled {image.name}"), *(("WARNING", described(finding, record.placement.chart)) for held in notes.to_list() for finding in held)))
                ),
                means,
                displayed_aspect(call.context).bind(record.placement.findings),
            )

        return self.located(call.identity, call.context).bind(lambda found: self.charting.read(call.identity, found[0], config).bind(lambda file: kept(*found, file)))

    @staticmethod
    def clear_samples(_call: Call[Empty], _image: bpy.types.Image, record: PlacedChart) -> Outcome[PlacedChart]:
        """Remove patch samples."""
        return Ok(msgspec.structs.replace(record, samples=()))

    def reset_chart(self, call: Call[Empty], _image: bpy.types.Image, record: PlacedChart) -> Outcome[PlacedChart]:
        """Reset chart layout."""
        return displayed_aspect(call.context).map(lambda ratio: record.positioned(self.charting.centered(record.placement.chart, ratio, record.placement.panorama)))

    @staticmethod
    def leave_view(call: Call[Empty], image: bpy.types.Image, record: PlacedChart) -> Outcome[PlacedChart]:
        """Show panorama holding chart."""
        return (
            rooted(bpy.types.SpaceImageEditor, call.context)
            .bind(lambda space: written(space, ("image",), image))
            .map(lambda _: record.positioned(msgspec.structs.replace(record.placement, panorama=None)))
        )

    @staticmethod
    def flip_chart(call: Call[Flipping], samples: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
        """Mirror patch order inside chart corners."""
        return Ok(samples[list(Mirror[call.properties.mirror].value)])

    @staticmethod
    def turn_chart(_call: Call[Empty], samples: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
        """Rotate patch order a quarter turn."""
        return Ok(numpy.roll(samples, 1, axis=0))

    @staticmethod
    def center_chart(call: Call[Empty], samples: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
        """Center chart in visible frame."""

        def middle(region: bpy.types.Region) -> NDArray[numpy.float64]:
            frame = framed(region)
            return numpy.array(((region.width / 2 - frame.x) / frame.width, (region.height / 2 - frame.y) / frame.height, 1.0), numpy.float64)

        return rooted(bpy.types.Region, call.context).map(lambda region: samples + (middle(region) - samples.mean(axis=0)) * (1.0, 1.0, 0.0))

    def view_chart(self, call: Call[ChartFraming]) -> Outcome[Answer]:
        """Show panorama chart in a rectilinear view."""
        config = PyOpenColorIO.GetCurrentConfig()

        def baked(image: bpy.types.Image, record: PlacedChart, chart: Attached[ChartImage], placement: ChartPlacement, file: ImageFile) -> Outcome[Answer]:
            plane = file.pixels
            view = option.of_optional(placement.panorama).default_with(PanoramaView)
            width = max(1, math.ceil(plane.shape[1] * view.view.field_of_view / math.tau))
            height = max(1, math.ceil(width / view.view.aspect))

            def warped() -> Outcome[Option[NDArray[numpy.float32]]]:
                return StMap.bake(width, height, view.to_panorama, view.source.extension, source_size=(plane.shape[1], plane.shape[0])).warp(plane).map(Some)

            return (
                Generated(
                    ownership=self.charting.views,
                    content=content_hash(PanoramaView, view, arrays=(plane,)),
                    name=f"{image.name} View",
                    plane=warped,
                    tag=Tag(space=Some(file.colorspace), view_as_render=Some(image.source != "GENERATED" and image.use_view_as_render)),
                )
                .made(call.identity, of=Some(image))
                .bind(
                    lambda shown: accumulated(
                        self.charting.placed.write(chart.struct(image), record.positioned(placement)).bind(
                            lambda _: rooted(bpy.types.SpaceImageEditor, call.context).bind(lambda space: written(space, ("image",), made))
                        )
                        for made in shown.to_list()
                    )
                )
                .map(lambda _: Done(notes=(("INFO", f"Viewing {image.name} chart"),)))
            )

        return self.located(call.identity, call.context).bind(
            lambda found: (
                (Some(found[1].placement) if found[1].placement.panorama is not None else found[1].placement.framed(call.properties.share))
                .to_result_with(lambda: Fault.of(Need.PLACED, found[0].name))
                .bind(lambda placement: self.charting.read(call.identity, found[0], config).bind(lambda file: baked(*found, placement, file)))
            )
        )

    def bound_operator[T: bpy.types.PropertyGroup, **P, R](
        self, form: type[T], apply: Callable[[Callable[P, R], Call[T]], Outcome[Answer]], step: Callable[P, R], /, *, icon: Option["rna_enums.IconItems"] = NOTHING, invoke: Option[Invoke[T]] = NOTHING
    ) -> Operator[T]:
        """Returns the operator running a step through `edited` or `moved` over the shown image's chart, described by the step."""
        return Operator[T](condition=Some(self.charting.imaged), form=form, run=update_wrapper(partial(apply, step), step), icon=icon, invoke=invoke)

    @cached_property
    def placing(self) -> Operator[Empty]:
        """Command placing the chosen chart on the shown image."""
        return Operator.of(Empty, condition=Some(self.charting.imaged))(self.place_chart)

    @cached_property
    def sampling(self) -> Operator[Empty]:
        """Command sampling the shown chart's patches."""
        return Operator.of(Empty, condition=Some(self.charting.imaged))(self.sample_chart)

    @cached_property
    def clearing(self) -> Operator[Empty]:
        """Command clearing the shown chart's samples after a confirmation."""
        return self.bound_operator(Empty, self.edited, self.clear_samples, invoke=Some(Popup[Empty](partial(bpy.types.WindowManager.invoke_confirm, confirm_text="Clear", icon="WARNING"))))

    @cached_property
    def flipping(self) -> Operator[Flipping]:
        """Command mirroring the shown chart's patch order."""
        return self.bound_operator(Flipping, self.moved, self.flip_chart)

    @cached_property
    def turning(self) -> Operator[Empty]:
        """Command turning the shown chart's patch order."""
        return self.bound_operator(Empty, self.moved, self.turn_chart, icon=Some("FILE_REFRESH"))

    @cached_property
    def centering(self) -> Operator[Empty]:
        """Command centering the shown chart in the visible frame."""
        return self.bound_operator(Empty, self.moved, self.center_chart, icon=Some("ALIGN_CENTER"))

    @cached_property
    def resetting(self) -> Operator[Empty]:
        """Command placing the shown chart again."""
        return self.bound_operator(Empty, self.edited, self.reset_chart, icon=Some("LOOP_BACK"))

    @cached_property
    def viewing(self) -> Operator[ChartFraming]:
        """Command showing the shown panorama chart in a rectilinear view."""
        return Operator.of(ChartFraming, icon=Some("ZOOM_SELECTED"), condition=Some(self.charting.imaged), invoke=Some(Popup[ChartFraming](partial(bpy.types.WindowManager.invoke_props_dialog))))(
            self.view_chart
        )

    @cached_property
    def leaving(self) -> Operator[Empty]:
        """Command returning from a chart view to its panorama."""
        return self.bound_operator(Empty, self.edited, self.leave_view, icon=Some("SCREEN_BACK"))

    # --- [HANDLES]

    def quad(self, identity: Identity, context: bpy.types.Context) -> Outcome[Option[Quad]]:
        """Returns the shown chart's corners in its alignment frame, Nothing while a corner falls behind its view."""
        return self.charting.charted(identity, context).map(lambda found: found.bind(lambda pair: pair[1].placement.viewed))

    def requad(self, identity: Identity, context: bpy.types.Context, quad: Quad) -> Outcome[None]:
        """Writes the shown chart's corners an edit of its alignment frame gives."""

        def realigned(image: bpy.types.Image, record: PlacedChart, chart: Attached[ChartImage]) -> Outcome[None]:
            return self.charting.placed.write(chart.struct(image), record.positioned(record.placement.realigned(quad)))

        return self.located(identity, context).bind(lambda found: realigned(*found))

    def frame_quad(self, identity: Identity, context: bpy.types.Context) -> Outcome[Option[FrameQuad]]:
        """Adapts `quad` to `ui.images.views.FrameQuad` for `FrameRegion`."""
        return self.quad(identity, context).map(lambda found: found.map(lambda held: FrameQuad(corners=held.corners)))

    def reframe_quad(self, identity: Identity, context: bpy.types.Context, quad: FrameQuad) -> Outcome[None]:
        """Adapts `ui.images.views.FrameQuad` back to `Quad` for `requad`."""
        return self.requad(identity, context, Quad(corners=quad.corners))

    def edge(self, identity: Identity, corners: tuple[int, int], context: bpy.types.Context) -> Outcome[Option[Matrix]]:
        """Places a flip button at the middle of the shown chart's edge between two corners."""
        return self.quad(identity, context).map(
            lambda found: found.bind(
                lambda quad: option.of_optional(context.region).map(framed).map(lambda frame: quad.samples[list(corners), :2].mean(axis=0) * (frame.width, frame.height) + (frame.x, frame.y))
            ).map(lambda at: Matrix.Translation((*at, 0.0)))
        )

    # --- [SECTIONS]

    @property
    def mirrors(self) -> tuple[tuple[Mirror, Icon, tuple[int, int]], ...]:
        """Each mirror axis with its button icon and the corners of the edge its gizmo sits on."""
        return ((Mirror.HORIZONTAL, self.horizontal, (0, 1)), (Mirror.VERTICAL, self.vertical, (0, 3)))

    @property
    def rows(self) -> tuple[RowContent, ...]:
        """Shown image's chart fields and the chart command groups."""
        return (
            Layout(
                builder=Some(
                    lambda identity: Ok(
                        tuple(
                            Property(target=Member(root=self.charting.charts, path=(name,), reach=Some(lambda context: self.charting.shown(identity, context).map(lambda images: images[0]))))
                            for name in annotated(ChartImage)
                        )
                    )
                )
            ),
            Layout(rows=tuple(OperatorButton(target=command) for command in (self.placing, self.sampling, self.clearing)), container=Some(grouped)),
            Layout(
                rows=(
                    *(OperatorButton(target=Placement(self.flipping, {"mirror": mirror.name}), keywords={"text": ""}, icon=Some(icon)) for mirror, icon, _ in self.mirrors),
                    *(OperatorButton(target=command, keywords={"text": ""}) for command in (self.turning, self.centering, self.resetting, self.viewing, self.leaving)),
                ),
                container=Some(grouped),
            ),
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Charts the edits read."""
        return (self.charting,)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the commands, the corner cage, and the flip buttons."""
        imaged = self.charting.imaged
        flips = tuple(
            Gizmo(
                kind="GIZMO_GT_button_2d",
                place=partial(self.edge, identity, corners),
                bind=(Placement(self.flipping, {"mirror": mirror.name}),),
                icon=Some(icon),
                properties={"scale_basis": HANDLE, "draw_options": frozenset({"OUTLINE", "BACKDROP"})},
                role=lambda ui: (ui.wcol_tool.inner, ui.wcol_tool.inner_sel),
            )
            for mirror, icon, corners in self.mirrors
        )
        return (
            self.placing,
            self.sampling,
            self.clearing,
            self.flipping,
            self.turning,
            self.centering,
            self.resetting,
            self.viewing,
            self.leaving,
            FrameRegion(
                key="chart_corners",
                read=partial(self.frame_quad, identity),
                write=partial(self.reframe_quad, identity),
                transform=frozenset({"TRANSLATE", "ROTATE", "SCALE"}),
                corners=True,
                shown=imaged,
                refreshes=(HandlerRefresh(handlers=bpy.app.handlers.depsgraph_update_post, ids=(bpy.types.Scene, bpy.types.Image)),),
            ),
            GizmoGroup(key="chart", space="IMAGE_EDITOR", read=lambda context: Ok(Some(context)), gizmos=flips, condition=Some(imaged)),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Baseline", "Browsing", "ChartEditing", "ChartFraming", "Flipping", "HistoryBrowser", "Mirror", "Noting", "active_viewer_slot", "render_viewer_state", "viewer_image"]
