"""Color charts over the pictures Image Editors show: placed, turned and dragged onto a photographed one, measured patch by patch, and framed in a view of a panorama."""

from collections.abc import Callable
from enum import Enum
from functools import cached_property, lru_cache, partial, wraps
import math
from typing import Annotated, ClassVar, Self, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option, snd, Some, try_downcast
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.overlays import Overlay
from rasm.addons.drawing.shaders import Geometry
from rasm.addons.gizmos import Gizmo, GizmoGroup
from rasm.addons.icons import Icon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import properties
from rasm.addons.layout.items import Content, Layout, separator
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Invoke, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.image_editor import image_aspect, image_editors, image_rect, show_image, shown_image
from rasm.addons.screens.quads import Corners, QuadEdit, QuadHandles
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.definitions import property_definitions
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.images import read_image
from rasm.image_data.settings import ImageSettings
from rasm.rasters.camera.panoramas import PanoramaView
from rasm.rasters.color.calibration import Colors, converted_colors
from rasm.rasters.color.charts import ChartPlacement, Clipped, Finding, PublishedChart, Reversed, Skewed, Wide
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import rgba
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Homography, Quad, StMap
from rasm.records.faults import combined, Fault, Faults, Outcome, Reason
from rasm.records.hashes import content_hash
from rasm.render.previews.feeds import PictureFeed
from rasm.review.frames import Frame, Frames, FrameSource, PICTURE, Place

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

# --- [CHARTS]


class PlacedChart(msgspec.Struct, frozen=True, kw_only=True):
    """Chart placed on an image, with the mean color of each patch once it was sampled."""

    placement: ChartPlacement = ChartPlacement()
    samples: Colors = ()
    colorspace: str = PyOpenColorIO.ROLE_SCENE_LINEAR

    def sampled(self, config: PyOpenColorIO.Config) -> Outcome[Option[Colors]]:
        """Returns the patch means in the scene-linear space of today's color definitions, Nothing before they are sampled."""
        return converted_colors(config, self.colorspace, PyOpenColorIO.ROLE_SCENE_LINEAR, self.samples).map(Some) if self.samples else Ok(NOTHING)

    def positioned(self, placement: ChartPlacement) -> Self:
        """Returns the chart at another placement, without what was sampled at the last one."""
        return self if placement == self.placement else msgspec.structs.replace(self, placement=placement, samples=())


class ShownChart(msgspec.Struct, frozen=True, kw_only=True):
    """Chart in an Image Editor. `image` holds it, and `shown` is that image or a rectilinear view of the panorama in it."""

    image: bpy.types.Image
    shown: bpy.types.Image
    record: PlacedChart
    opacity: float

    @property
    def aligned(self) -> Option[ChartPlacement]:
        """Placement over the picture on screen, Nothing while a corner lies behind the view."""
        placement = self.record.placement
        return placement.viewed.map(lambda quad: msgspec.structs.replace(placement, quad=quad, panorama=None))

    def unaligned(self) -> Faults:
        """Refuses corners no chart fits."""
        return Fault.of(Reason.UNMET, self.image.name, member="chart corners that form a convex shape in view")

    def moved(self, move: Callable[[NDArray[numpy.float64]], NDArray[numpy.float64]], /) -> Outcome[PlacedChart]:
        """Returns the chart with its corners where `move` puts them on screen."""
        placement = self.record.placement
        corners = placement.aligned.bind(lambda found: found.to_result_with(self.unaligned)).map(lambda homography: move(homography.quad.samples))
        return corners.map(lambda samples: self.record.positioned(placement.realigned(Quad.of(samples))))


class ChartImage(bpy.types.PropertyGroup):
    """Chart over an image: whether it draws, the chart a placement takes, and how opaque its patches are. The placement and the samples are stored on the group."""

    shown: Annotated[bool, bpy.props.BoolProperty(name="Show Chart", description="Draw chart and handles over image", default=True)]
    chart: Annotated[str, bpy.props.EnumProperty(name="Chart", description="Chart a placement positions", items=enum_items(PublishedChart))]
    opacity: Annotated[float, bpy.props.FloatProperty(name="Opacity", description="Patch fill opacity", subtype="FACTOR", min=0.0, max=1.0, default=0.5)]


# --- [EDITING]


class Mirror(Enum):
    """Patch order mirror axis, valued by its corner permutation in `Quad` corner order."""

    HORIZONTAL = (1, 0, 3, 2)
    VERTICAL = (3, 2, 1, 0)


class ChartFraming(bpy.types.PropertyGroup):
    """Share of the view width a framed chart spans."""

    share: Annotated[float, bpy.props.FloatProperty(name="Share", description="View width chart spans", subtype="FACTOR", min=0.01, max=1.0, default=0.5)]


class Flipping(bpy.types.PropertyGroup):
    """Flip axis."""

    mirror: Annotated[str, bpy.props.EnumProperty(name="Mirror", description="Patch order mirror axis", items=enum_items(Mirror))]


class ChartEditing(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Places, edits and samples a chart over the pictures `frames` reads, with buttons under the `horizontal` and `vertical` icons that flip it."""

    charts: ClassVar[Attachment[ChartImage]] = Attachment(key="chart", form=ChartImage, owner=bpy.types.Image)
    placed: ClassVar[RecordProperty[PlacedChart]] = RecordProperty(name="placed", decoder=msgspec.msgpack.Decoder(PlacedChart))
    views: ClassVar[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="chart_view", persistence=Persistence.USED)

    frames: Frames
    horizontal: Icon
    vertical: Icon

    # --- [READS]

    def images(self, addon: Addon, context: bpy.types.Context) -> Option[tuple[bpy.types.Image, bpy.types.Image]]:
        """Returns the image whose chart an editor shows and the image it shows, which differ for a view of a panorama."""

        def pair(shown: bpy.types.Image) -> tuple[bpy.types.Image, bpy.types.Image]:
            return self.views.tag(addon.manifest.id, shown).bind(lambda mark: option.of_optional(try_downcast(bpy.types.Image, mark.source))).default_value(shown), shown

        return shown_image(context.space_data).map(pair)

    def charted(self, addon: Addon, context: bpy.types.Context) -> Outcome[Option[ShownChart]]:
        """Returns the chart an editor draws. A panorama draws none while its chart is framed in a view, which draws it in its place."""

        def over(image: bpy.types.Image, shown: bpy.types.Image, held: Attached[ChartImage]) -> Outcome[Option[ShownChart]]:
            if not held.stored(image) or not (group := held.struct(image)).shown:
                return Ok(NOTHING)
            charts = self.placed.read(group).map(lambda found: found.map(lambda record: ShownChart(image=image, shown=shown, record=record, opacity=group.opacity)))
            return charts.map(lambda found: found.filter(lambda chart: (chart.record.placement.panorama is not None) == (image != shown)))

        return self.images(addon, context).map(lambda pair: self.charts.bound(addon).bind(partial(over, *pair))).default_value(Ok(NOTHING))

    def located(self, call: Call) -> Outcome[ShownChart]:
        """Returns the chart the calling editor draws, refusing one without."""
        return self.charted(call.addon, call.context).bind(lambda found: found.to_result_with(partial(Fault.of, Reason.ABSENT, call.context.space_data, member="color chart")))

    def record(self, addon: Addon, image: bpy.types.Image) -> Outcome[PlacedChart]:
        """Returns the chart an image holds, leaving one without as it is and refusing it."""
        found = self.charts.bound(addon).bind(lambda held: self.placed.read(held.struct(image)) if held.stored(image) else Ok(NOTHING))
        return found.bind(lambda record: record.to_result_with(partial(Fault.of, Reason.ABSENT, image.name, member="color chart")))

    def sampled(self, addon: Addon, _owner: object, image: bpy.types.Image) -> bool:
        """Whether an image holds a sampled chart, for pointers that offer those alone."""
        return self.record(addon, image).map(lambda record: bool(record.samples)).default_value(value=False)

    def plate(self, call: Call, chart: ShownChart) -> Outcome[ImageFile]:
        """Reads the image that holds a chart, before its effects and in scene-linear colors, data as it is."""
        config = PyOpenColorIO.GetCurrentConfig()

        def read(found: Option[FrameSource]) -> Outcome[ImageFile]:
            framed = found.map(lambda source: self.frames.read(call.addon, source, codes=False).map(lambda frame: frame.file(effects=False)))
            return framed.default_with(lambda: read_image(chart.image, config).map(lambda file: msgspec.structs.replace(file, pixels=rgba(file.pixels))))

        shown = chart.image == chart.shown
        return (self.frames.source(call.addon, call.context).map(lambda found: found.map(snd)) if shown else self.frames.sourced(call.addon, chart.image)).bind(read)

    @staticmethod
    def centered(chart: PublishedChart, ratio: float, panorama: PanoramaView | None = None) -> ChartPlacement:
        """Returns a chart centered on the image across half its width, its cells square at the image's aspect ratio."""
        columns, rows = chart.shape
        return ChartPlacement(chart=chart, panorama=panorama).realigned(Quad.of((Quad().samples[:, :2] - 0.5) * (0.5, 0.5 * ratio * rows / columns) + 0.5))

    # --- [WRITES]

    def store(self, addon: Addon, image: bpy.types.Image, record: PlacedChart) -> Outcome[None]:
        """Keeps a chart on an image, and measures its patches again where an editor shows them."""
        return self.charts.read(addon, image).bind(lambda group: self.placed.write(group, record)).map(lambda _: self.means.refresh(addon))

    def editing[T: bpy.types.PropertyGroup = bpy.types.PropertyGroup](
        self, change: Callable[[Call[T], ShownChart], Outcome[PlacedChart]], /, *, form: type[T] | None = None, icon: "rna_enums.IconItems | None" = None, invoke: Invoke[T] | None = None
    ) -> Operator[T]:
        """Returns the operator that stores a change of the chart on screen, under the name and description of its function."""

        @wraps(change)
        def edited(call: Call[T]) -> Outcome[OperatorResult]:
            def stored(chart: ShownChart, revised: PlacedChart) -> Outcome[OperatorResult]:
                kept = Ok(Cancelled(reason=f"{chart.image.name} chart unchanged"))
                return kept if revised == chart.record else self.store(call.addon, chart.image, revised).map(lambda _: Finished())

            return self.located(call).bind(lambda chart: change(call, chart).bind(partial(stored, chart)))

        return Operator[T](condition=PICTURE, form=form, run=edited, icon=icon, invoke=invoke)

    # --- [COMMANDS]

    def place_chart(self, call: Call) -> Outcome[OperatorResult]:
        """Place a square-cell chart at shown image center."""
        addon, context = call.addon, call.context

        def placed(images: tuple[bpy.types.Image, bpy.types.Image], ratio: float) -> Outcome[None]:
            image, shown = images
            panorama = Ok(None) if image == shown else self.record(addon, image).map(lambda held: held.placement.panorama)
            chosen = self.charts.read(addon, image).map(lambda group: PublishedChart[group.chart])
            return combined(chosen, panorama).bind(lambda chart, view: self.store(addon, image, PlacedChart(placement=self.centered(chart, ratio, view))))

        images = self.images(addon, context).to_result_with(partial(Fault.of, Reason.ABSENT, context.space_data, member="image"))
        return combined(images, image_aspect(context)).bind(placed).map(lambda _: Finished())

    def sample_chart(self, call: Call) -> Outcome[OperatorResult]:
        """Measure each patch's mean color, reporting the chart's placement findings."""

        def measured(chart: ShownChart, file: ImageFile) -> Outcome[OperatorResult]:
            placement = chart.record.placement

            def saved(means: tuple[Homography, Colors], findings: Option[tuple[Finding, ...]]) -> Outcome[OperatorResult]:
                revised = msgspec.structs.replace(chart.record, samples=means[1], colorspace=file.colorspace)
                notes = (("INFO", f"Sampled {chart.image.name}"), *(("WARNING", _described(finding, placement.chart)) for finding in findings.default_value(())))
                return self.store(call.addon, chart.image, revised).map(lambda _: Finished(reports=notes))

            means = placement.means(file.pixels).bind(lambda found: found.to_result_with(chart.unaligned))
            return combined(means, image_aspect(call.context).bind(placement.findings)).bind(saved)

        return self.located(call).bind(lambda chart: self.plate(call, chart).bind(partial(measured, chart)))

    def view_chart(self, call: Call[ChartFraming]) -> Outcome[OperatorResult]:
        """Show panorama chart in a rectilinear view."""

        def viewed(chart: ShownChart, placement: ChartPlacement, file: ImageFile) -> Outcome[OperatorResult]:
            image, view, (height, width) = chart.image, placement.panorama or PanoramaView(), file.pixels.shape[:2]
            across = max(1, math.ceil(width * view.view.field_of_view / math.tau))
            up = max(1, math.ceil(across / view.view.aspect))

            def warped() -> Outcome[Option[NDArray[numpy.float32]]]:
                return StMap.bake(across, up, view.to_panorama, view.source.extension, source_size=(width, height)).warp(file.pixels).map(Some)

            made = GeneratedImage(
                ownership=self.views,
                content=content_hash(PanoramaView, view, arrays=(file.pixels,)),
                name=f"{image.name} View",
                pixels=warped,
                settings=ImageSettings(colorspace=file.colorspace, use_view_as_render=image.source != "GENERATED" and image.use_view_as_render),
            ).acquire(call.addon.manifest.id, source=image)
            stored = made.bind(lambda held: self.store(call.addon, image, chart.record.positioned(placement)).map(lambda _: held.default_value(image)))
            return stored.bind(partial(show_image, call.context)).map(lambda _: Finished(reports=(("INFO", f"Viewing {image.name} chart"),)))

        def framed(chart: ShownChart) -> Outcome[OperatorResult]:
            placement = chart.record.placement
            wanted = Some(placement) if placement.panorama is not None else placement.framed(call.properties.share)
            return combined(wanted.to_result_with(chart.unaligned), self.plate(call, chart)).bind(partial(viewed, chart))

        return self.located(call).bind(framed)

    @staticmethod
    def clear_samples(_call: Call, chart: ShownChart) -> Outcome[PlacedChart]:
        """Remove patch samples."""
        return Ok(msgspec.structs.replace(chart.record, samples=()))

    def reset_chart(self, call: Call, chart: ShownChart) -> Outcome[PlacedChart]:
        """Reset chart layout."""
        placement = chart.record.placement
        return image_aspect(call.context).map(lambda ratio: chart.record.positioned(self.centered(placement.chart, ratio, placement.panorama)))

    @staticmethod
    def leave_view(call: Call, chart: ShownChart) -> Outcome[PlacedChart]:
        """Show panorama holding chart."""
        return show_image(call.context, chart.image).map(lambda _: chart.record.positioned(msgspec.structs.replace(chart.record.placement, panorama=None)))

    @staticmethod
    def flip_chart(call: Call[Flipping], chart: ShownChart) -> Outcome[PlacedChart]:
        """Mirror patch order inside chart corners."""
        return chart.moved(lambda corners: corners[list(Mirror[call.properties.mirror].value)])

    @staticmethod
    def turn_chart(_call: Call, chart: ShownChart) -> Outcome[PlacedChart]:
        """Rotate patch order a quarter turn."""
        return chart.moved(lambda corners: numpy.roll(corners, 1, axis=0))

    @staticmethod
    def center_chart(call: Call, chart: ShownChart) -> Outcome[PlacedChart]:
        """Center chart in visible frame."""

        def centered(region: bpy.types.Region) -> Outcome[PlacedChart]:
            frame = image_rect(region)
            middle = numpy.array(((region.width / 2 - frame.x) / frame.width, (region.height / 2 - frame.y) / frame.height, 1.0), numpy.float64)
            return chart.moved(lambda corners: corners + (middle - corners.mean(axis=0)) * (1.0, 1.0, 0.0))

        return context_member(call.context, bpy.types.Region).bind(centered)

    @cached_property
    def flipping(self) -> Operator[Flipping]:
        """Command mirroring the shown chart's patch order."""
        return self.editing(self.flip_chart, form=Flipping)

    @cached_property
    def sampling_commands(self) -> tuple[Operator, ...]:
        """Chart placement and sample operations with text labels."""
        command = Operator.of(condition=PICTURE)
        return command(self.place_chart), command(self.sample_chart), self.editing(self.clear_samples, invoke=Popup.confirm(confirm_text="Clear", icon="WARNING"))

    @cached_property
    def framing_commands(self) -> tuple[Operator | Operator[ChartFraming], ...]:
        """Chart orientation, placement and panorama controls with native icons."""
        return (
            self.editing(self.turn_chart, icon="FILE_REFRESH"),
            self.editing(self.center_chart, icon="ALIGN_CENTER"),
            self.editing(self.reset_chart, icon="LOOP_BACK"),
            Operator.of(ChartFraming, icon="ZOOM_SELECTED", condition=PICTURE, invoke=Popup[ChartFraming].dialog())(self.view_chart),
            self.editing(self.leave_view, icon="SCREEN_BACK"),
        )

    # --- [PATCHES]

    @cached_property
    def means(self) -> PictureFeed[Place, tuple[FrameSource, DisplayView, ChartPlacement], NDArray[numpy.float32] | None]:
        """Display color of the scene-linear mean of each patch on screen, `None` for corners no chart fits."""

        def asked(addon: Addon, editor: bpy.types.Context, source: FrameSource, _frame: Frame) -> Outcome[tuple[FrameSource, DisplayView, ChartPlacement] | None]:
            def requested(placement: ChartPlacement) -> Outcome[tuple[FrameSource, DisplayView, ChartPlacement] | None]:
                return self.frames.view(editor).map(lambda view: (source, view, placement))

            return self.charted(addon, editor).bind(lambda found: found.bind(lambda chart: chart.aligned).map(requested).default_value(Ok(None)))

        def measured(addon: Addon, request: tuple[FrameSource, DisplayView, ChartPlacement]) -> Outcome[NDArray[numpy.float32] | None]:
            source, view, placement = request

            def formed(frame: Frame) -> Outcome[NDArray[numpy.float32] | None]:
                means = placement.means(frame.file().pixels)
                return means.bind(lambda found: found.map(lambda held: view.form(frame.config, numpy.asarray(held[1], dtype=numpy.float32), frame.working)).default_value(Ok(None)))

            return self.frames.read(addon, source).bind(formed)

        return self.frames.feed(asked, measured)

    def patches(self, addon: Addon, context: bpy.types.Context) -> Outcome[Option[tuple[Geometry, ...]]]:
        """Returns the patches on screen, edged in their published colors and filled with those of the picture under them once these are measured."""
        config = PyOpenColorIO.GetCurrentConfig()

        def layered(chart: ShownChart, placement: ChartPlacement) -> Outcome[Option[tuple[Geometry, ...]]]:
            fills = self.frames.made(self.means, addon, context).bind(option.of_optional)
            edges = self.frames.view(context).bind(lambda view: _published(placement.chart, view, config.getCacheID(config.getCurrentContext())))
            return combined(placement.aligned, edges).map(
                lambda found, colors: found.map(lambda homography: _patch_layers(homography.to_image(placement.footprints)[..., :2], colors, fills, chart.opacity))
            )

        return self.charted(addon, context).bind(lambda found: found.bind(lambda chart: chart.aligned.map(partial(layered, chart))).default_value(Ok(NOTHING)))

    # --- [HANDLES]

    def quad_edit(self, addon: Addon, context: bpy.types.Context) -> Outcome[Option[QuadEdit]]:
        """Returns the corners of the chart on screen to drag."""

        def editing(chart: ShownChart) -> Option[QuadEdit]:
            owner, record = IdReference.of(chart.image), chart.record

            def edit(initial: Quad) -> QuadEdit:
                def write(corners: Corners) -> Outcome[None]:
                    changed = record if corners == initial.corners else record.positioned(record.placement.realigned(Quad(corners=corners)))
                    return owner.resolve().bind(lambda live: self.store(addon, live, changed))

                return QuadEdit(corners=initial.corners, write=write)

            return record.placement.viewed.map(edit)

        return self.charted(addon, context).map(lambda found: found.bind(editing))

    def edge(self, addon: Addon, corners: tuple[int, int], context: bpy.types.Context) -> Outcome[Option[Matrix]]:
        """Finds the middle of the chart's edge between two corners, where the button that flips it sits."""

        def middle(chart: ShownChart, region: bpy.types.Region) -> Option[Matrix]:
            frame = image_rect(region)
            shares = chart.record.placement.viewed.map(lambda quad: quad.samples[list(corners), :2].mean(axis=0))
            return shares.map(lambda share: Matrix.Translation((*(share * (frame.width, frame.height) + (frame.x, frame.y)), 0.0)))

        return combined(self.charted(addon, context), context_member(context, bpy.types.Region)).map(lambda found, region: found.bind(lambda chart: middle(chart, region)))

    # --- [SECTIONS]

    @property
    def mirrors(self) -> tuple[tuple[Mirror, Icon, tuple[int, int]], ...]:
        """Each mirror axis with its button icon and the corners of the edge its gizmo sits on."""
        return ((Mirror.HORIZONTAL, self.horizontal, (0, 1)), (Mirror.VERTICAL, self.vertical, (0, 3)))

    @property
    def rows(self) -> tuple[Content, ...]:
        """Shown image's chart fields and the chart command groups."""

        def holder(addon: Addon, context: bpy.types.Context) -> Option[bpy.types.Image]:
            return self.images(addon, context).map(lambda images: images[0])

        return (
            *properties(self.charts, *property_definitions(ChartImage), owner=holder),
            Layout(separator("LINE"), Layout.grid(*map(Button, self.sampling_commands), align=True)),
            Layout(
                separator("LINE"),
                Layout.grid(
                    *(Button(OperatorCall(self.flipping, {"mirror": mirror.name}), text="", icon=icon) for mirror, icon, _ in self.mirrors),
                    *(Button(command, text="") for command in self.framing_commands),
                    align=True,
                ),
            ),
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """The charts, the pictures under them, and the colors measured there."""
        return (self.charts, self.frames, self.means)

    def declarations(self, addon: Addon) -> Declarations:
        """Returns the commands, the patches, the corner cage, and the flip buttons."""

        def refreshed() -> Outcome[None]:
            self.means.refresh(addon)
            return Ok(None)

        flips = tuple(
            Gizmo(
                kind="GIZMO_GT_button_2d",
                matrix=partial(self.edge, addon, corners),
                target=(OperatorCall(self.flipping, {"mirror": mirror.name}),),
                icon=icon,
                properties={"scale_basis": 0.2, "draw_options": frozenset({"OUTLINE", "BACKDROP"})},
                colors=lambda ui: (ui.wcol_tool.inner, ui.wcol_tool.inner_sel),
            )
            for mirror, icon, corners in self.mirrors
        )
        drawn = (self.means.changed(addon), (self.charts, "shown"), (self.charts, "opacity"), bpy.types.Image)
        return (
            self.views,
            *self.sampling_commands,
            self.flipping,
            *self.framing_commands,
            Subscription(self.charts, ("shown",), refreshed),
            Overlay(area=image_editors(PICTURE), read=self.patches, draw=_draw_patches, triggers=drawn),
            QuadHandles(
                key="chart_corners",
                read=partial(self.quad_edit, addon),
                transform=frozenset({"TRANSLATE", "ROTATE", "SCALE"}),
                corners=True,
                condition=PICTURE,
                triggers=(bpy.types.Scene, bpy.types.Image),
            ),
            GizmoGroup(key="chart", space="IMAGE_EDITOR", read=lambda _addon, context: Ok(Some(context)), gizmos=flips, condition=PICTURE),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _described(finding: Finding, chart: PublishedChart, /) -> str:
    match finding:
        case Reversed():
            return "Chart reads reversed"
        case Skewed(narrowest=narrowest, widest=widest):
            return f"Corner angles run {math.degrees(narrowest):.0f} to {math.degrees(widest):.0f} degrees"
        case Wide(field_of_view=field_of_view):
            return f"View spans {math.degrees(field_of_view):.0f} degrees"
        case Clipped(patches=patches):
            return f"Patches {', '.join(chart.checker.patches[index] for index in patches)} leave image"


# --- [DRAWING]


@lru_cache(maxsize=16)
def _published(chart: PublishedChart, view: DisplayView, _version: str, /) -> Outcome[NDArray[numpy.float32]]:
    """Forms the published colors of a chart through a view, once for each version of the color definitions."""
    config = PyOpenColorIO.GetCurrentConfig()
    return chart.values(config).bind(lambda colors: view.form(config, numpy.asarray(colors, dtype=numpy.float32)))


def _patch_layers(corners: NDArray[numpy.float64], edges: NDArray[numpy.float32], fills: Option[NDArray[numpy.float32]], opacity: float, /) -> tuple[Geometry, ...]:
    """Builds the edges of each patch in one color, over its fill in another where there is one."""
    count, vertices, _ = corners.shape
    positions, starts = corners.reshape(-1, 2), (numpy.arange(count, dtype=numpy.uint32) * vertices)[:, None, None]

    def shaded(colors: NDArray[numpy.float32], alpha: float) -> NDArray[numpy.float32]:
        return numpy.repeat(numpy.column_stack((colors, numpy.full(count, alpha, numpy.float32))), vertices, axis=0)

    def indexed(elements: ArrayLike) -> NDArray[numpy.uint32]:
        parts = numpy.asarray(elements, numpy.uint32)
        return (starts + parts).reshape(-1, parts.shape[1])

    filled = fills.map(lambda colors: Geometry.of("TRIS", positions, shaded(colors, opacity), indices=indexed(((0, 1, 2), (0, 2, 3)))))
    return (*filled.to_list(), Geometry.of("LINES", positions, shaded(edges, 1.0), indices=indexed(((0, 1), (1, 2), (2, 3), (3, 0)))))


def _draw_patches(layers: tuple[Geometry, ...], canvas: Canvas, /) -> None:
    """Draws the patches over the picture, clipped to the visible region."""

    def drawn() -> None:
        for layer in layers:
            canvas.draw(layer, within=image_rect(canvas.region))

    canvas.clipped(canvas.extent, drawn)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ChartEditing", "ChartImage", "PlacedChart"]
