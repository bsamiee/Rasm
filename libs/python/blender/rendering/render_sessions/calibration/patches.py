"""Color chart placement, sampling, and Image Editor overlays."""

from contextlib import nullcontext
from enum import StrEnum
from functools import partial
from typing import Annotated, ClassVar, Final, Self

import bpy
from cachetools import LRUCache
from expression import NOTHING, Ok, Option, option, Some, try_downcast
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.datablocks.ids.ownership import Ownership, Saved
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.enums import enum_choices
from rasm.datablocks.rna.paths import root_in
from rasm.datablocks.snapshots.storage import Stored
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.charts import Layer
from rasm.editors.drawing.handlers import HandlerRefresh
from rasm.editors.drawing.state import mapped
from rasm.editors.images.render_viewer import editor_image
from rasm.editors.images.views import framed, image_type, overlaid, RESULT
from rasm.editors.resources.theme import Metrics
from rasm.image_data.pixels.conversion import editor_view
from rasm.rasters.color.calibration import Colors, converted_colors
from rasm.rasters.color.charts import ChartPlacement, PublishedChart
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.geometry.frames import Homography, Quad
from rasm.rasters.geometry.panoramas import PanoramaView
from rasm.records.faults import Fault, joined, Outcome
from rasm.render_sessions.previews.revisions import REVISIONS
from rasm.render_sessions.previews.scheduling import PreviewQueue
from rasm.render_sessions.review.history import RenderHistory

# --- [TYPES] ----------------------------------------------------------------------------


class Need(StrEnum):
    """Chart requirement, each value the report template of its fault over the subject lacking it."""

    PLACED = "Requires {subject} chart corners bounding a convex quad in view"
    SAMPLED = "Requires every {subject} patch sampled"
    CHOSEN = "Requires {subject} image with sampled chart"
    MATCHED = "Requires target on source chart {subject}"
    LIT = "Requires lit neutral patch in {subject} and target"


# --- [MODELS] ---------------------------------------------------------------------------


class PlacedChart(msgspec.Struct, frozen=True, kw_only=True):
    """Chart placement on an image and optional color-managed patch means."""

    placement: ChartPlacement = ChartPlacement()
    samples: Colors = ()
    colorspace: str = PyOpenColorIO.ROLE_SCENE_LINEAR

    def sampled(self, config: PyOpenColorIO.Config) -> Outcome[Option[Colors]]:
        """Returns sampled patch means in the current scene-linear space, absent before sampling."""
        return converted_colors(config, self.colorspace, PyOpenColorIO.ROLE_SCENE_LINEAR, self.samples).map(Some) if self.samples else Ok(NOTHING)

    def positioned(self, placement: ChartPlacement) -> Self:
        """Returns a changed placement without measurements from its prior patch footprints."""
        return self if placement == self.placement else msgspec.structs.replace(self, placement=placement, samples=())


class ChartImage(bpy.types.PropertyGroup):
    """Chart over an image: whether it draws, the chart a placement positions, and its patch fill opacity, its placement and samples stored on the group."""

    shown: Annotated[bool, bpy.props.BoolProperty(name="Show Chart", description="Draw chart and handles over image", default=True)]
    chart: Annotated[str, bpy.props.EnumProperty(name="Chart", description="Chart a placement positions", items=enum_choices(PublishedChart))]
    opacity: Annotated[float, bpy.props.FloatProperty(name="Opacity", description="Patch fill opacity", subtype="FACTOR", min=0.0, max=1.0, default=0.5)]


# --- [STATE] ----------------------------------------------------------------------------

PATCHES: Final = Resource[LRUCache[tuple[int, int, int, float, str, DisplayView, ChartPlacement], tuple[Layer, Layer]]](
    made=lambda _identity: nullcontext(LRUCache(64)), renewed=Some(lambda held: LRUCache(held.maxsize))
)

# --- [SERVICES] -------------------------------------------------------------------------


class Charting(msgspec.Struct, frozen=True, kw_only=True):
    """Reference chart placement and sampling over images."""

    # --- [STATE]

    charts: ClassVar[Attachment[ChartImage]] = Attachment(key="chart", form=ChartImage, owner=bpy.types.Image)
    placed: ClassVar[Stored[PlacedChart]] = Stored(name="placed", decoder=msgspec.msgpack.Decoder(PlacedChart))
    views: ClassVar[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="chart_view", saved=Saved.USED)
    imaged: ClassVar[Condition] = RESULT | image_type(("IMAGE",))

    # --- [READS]

    def shown(self, identity: Identity, context: bpy.types.Context) -> Option[tuple[bpy.types.Image, bpy.types.Image]]:
        """Return the chart owner and the image shown in its viewer."""

        def pair(image: bpy.types.Image) -> tuple[bpy.types.Image, bpy.types.Image]:
            owner = self.views.marked(identity.manifest.id, image).bind(lambda mark: mark.of).bind(lambda block: option.of_optional(try_downcast(bpy.types.Image, block)))
            return owner.default_value(image), image

        return editor_image(context).map(pair)

    def charted(self, identity: Identity, context: bpy.types.Context) -> Outcome[Option[tuple[bpy.types.Image, PlacedChart, Attached[ChartImage], bpy.types.Image]]]:
        """Returns the shown image's drawn chart, its panorama's chart for a chart view image, `Nothing` while the editor shows no charted image."""

        def held(chart: Attached[ChartImage], pair: tuple[bpy.types.Image, bpy.types.Image]) -> Outcome[Option[tuple[bpy.types.Image, PlacedChart, Attached[ChartImage], bpy.types.Image]]]:
            image, shown = pair
            return self.kept(chart, image).map(
                lambda found: found.filter(lambda kept: chart.struct(image).shown and (kept.placement.panorama is not None) == (image != shown)).map(lambda kept: (image, kept, chart, shown))
            )

        return self.charts.bound(identity).bind(lambda chart: self.shown(identity, context).map(lambda pair: held(chart, pair)).default_value(Ok(NOTHING)))

    def kept(self, chart: Attached[ChartImage], image: bpy.types.Image) -> Outcome[Option[PlacedChart]]:
        """Returns an image's stored chart, `Nothing` for an image no write left a chart on, its attachment group left uncreated."""
        return self.placed.read(chart.struct(image)) if chart.stored(image) else Ok(NOTHING)

    def record(self, identity: Identity, image: bpy.types.Image) -> Outcome[PlacedChart]:
        """Returns an image's chart, sampled fault naming an image holding none."""
        return self.charts.bound(identity).bind(lambda chart: self.kept(chart, image)).bind(lambda found: found.to_result_with(lambda: Fault.of(Need.SAMPLED, image.name)))

    def sampled(self, identity: Identity, _owner: object, image: bpy.types.Image) -> bool:
        """Returns whether an image holds a chart with every patch sampled, the poll of an image pointer choosing sampled charts."""
        return self.record(identity, image).map(lambda record: bool(record.samples)).default_value(value=False)

    @staticmethod
    def centered(chart: PublishedChart, ratio: float, panorama: PanoramaView | None = None) -> ChartPlacement:
        """Returns a chart centered on the image across half its width, its cells square at the image's aspect ratio."""
        columns, rows = chart.shape
        return ChartPlacement(chart=chart, panorama=panorama).realigned(Quad.of((Quad().samples[:, :2] - 0.5) * (0.5, 0.5 * ratio * rows / columns) + 0.5))

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Chart attachment, patch cache, and recorded render sources."""
        return self.charts, PATCHES, PreviewQueue(), RenderHistory()

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns chart views and the cached patch overlay."""
        return (
            self.views,
            overlaid(
                partial(self.patches, identity),
                draw_patches,
                self.imaged,
                (RenderHistory.signal[identity], HandlerRefresh(handlers=bpy.app.handlers.depsgraph_update_post, ids=(bpy.types.Scene, bpy.types.Image))),
            ),
        )

    def patches(self, identity: Identity, _metrics: Metrics, /) -> Outcome[Option[tuple[Layer, Layer]]]:
        """Returns patch layers keyed by the effective view and complete aligned placement."""
        context, config = bpy.context, PyOpenColorIO.GetCurrentConfig()
        cache, revisions = PATCHES[identity], REVISIONS[identity]
        scene_key = root_in(bpy.types.Scene, context).map(lambda scene: (scene.session_uid, revisions.revision(scene))).default_value((0, 0))

        def computed(shown: bpy.types.Image, opacity: float, placement: ChartPlacement, view: DisplayView) -> Outcome[Option[tuple[Layer, Layer]]]:
            key = (*scene_key, shown.session_uid, opacity, config.getCacheID(config.getCurrentContext()), view, placement)
            if (layers := cache.get(key)) is not None:
                return Ok(Some(layers))

            def sampled(reference: NDArray[numpy.float32], pixels: NDArray[numpy.float32]) -> Outcome[Option[tuple[Layer, Layer]]]:
                make = partial(patch_layers, placement, opacity, reference)
                return placement.means(pixels).map(lambda samples: samples.starmap(make).map(lambda layers: cache.setdefault(key, layers)))

            target = placement.chart.values(config).bind(lambda colors: view.form(config, numpy.asarray(colors, dtype=numpy.float32)))
            plate = RenderHistory.image(identity, shown, config).bind(lambda file: view.form(config, file.rgba(), file.colorspace))
            return joined(sampled, target, plate)

        def layered(charted: tuple[bpy.types.Image, PlacedChart, Attached[ChartImage], bpy.types.Image]) -> Outcome[Option[tuple[Layer, Layer]]]:
            image, record, chart, shown = charted

            def aligned(quad: Quad) -> Outcome[Option[tuple[Layer, Layer]]]:
                placement = msgspec.structs.replace(record.placement, quad=quad, panorama=None)
                return editor_view(context, shown, config).bind(partial(computed, shown, float(chart.struct(image).opacity), placement))

            return record.placement.viewed.map(aligned).default_value(Ok(NOTHING))

        return self.charted(identity, context).bind(lambda found: found.map(layered).default_value(Ok(NOTHING)))


def patch_layers(placement: ChartPlacement, opacity: float, reference: NDArray[numpy.float32], homography: Homography, samples: Colors, /) -> tuple[Layer, Layer]:
    """Builds indexed triangle fills and edge lines for the transformed patch footprints."""
    corners = homography.to_image(placement.footprints)[..., :2]
    count, vertices, _ = corners.shape
    positions = corners.reshape(-1, 2).astype(numpy.float32)
    starts = (numpy.arange(count, dtype=numpy.uint32) * vertices)[:, None, None]
    alphas = numpy.concatenate((numpy.full((count, 1), opacity, numpy.float32), numpy.ones((count, 1), numpy.float32)))
    colors = numpy.concatenate((numpy.asarray(samples, numpy.float32), reference))
    fills, lines = numpy.split(numpy.repeat(numpy.column_stack((colors, alphas)), vertices, axis=0), 2)
    return (
        Layer.of("TRIS", positions, fills, indices=Some((starts + numpy.array(((0, 1, 2), (0, 2, 3)), numpy.uint32)).reshape(-1, 3))),
        Layer.of("LINES", positions, lines, indices=Some((starts + numpy.array(((0, 1), (1, 2), (2, 3), (3, 0)), numpy.uint32)).reshape(-1, 2))),
    )


def draw_patches(state: tuple[Layer, Layer], canvas: Canvas, /) -> None:
    """Draws the chart fills and edges in the native frame, clipped to the visible region."""

    def drawn() -> None:
        with mapped(framed(canvas.region)):
            fill, edge = state
            fill.drawn(canvas)
            edge.drawn(canvas)

    canvas.clipped(canvas.extent, drawn)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ChartImage", "Charting", "Need", "PlacedChart"]
