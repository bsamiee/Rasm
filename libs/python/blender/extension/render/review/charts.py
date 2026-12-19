"""Color chart placement, sampling, and Image Editor overlays."""

from contextlib import nullcontext
from enum import StrEnum
from typing import Annotated, ClassVar, Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.calibration import ChartPlacement, Colors, converted_colors, PublishedChart
from rasm.imaging.color.processors import converted_image, DisplayView
from rasm.imaging.files.buffers import rgba
from rasm.imaging.files.images import ImageFile
from rasm.imaging.geometry.frames import Homography, Quad
from rasm.imaging.geometry.panoramas import PanoramaView
from rasm.records.faults import Fault, joined, Outcome, Reason

from ...data.ids.ownership import Ownership, Saved
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, Declaration, Resource
from ...data.rna.conditions import Condition
from ...data.rna.enums import enum_choices
from ...data.rna.paths import root_in
from ...settings.attachments import Attached, Attachment
from ...settings.storage import Stored
from ...ui.drawing.canvas import Canvas, DrawType
from ...ui.drawing.charts import Layer
from ...ui.drawing.handlers import HandlerRefresh
from ...ui.images.views import framed, image_type, overlaid, RESULT
from ...ui.resources.theme import Metrics
from ...ui.screens.areas import editor_image
from ..color.buffers import editor_view, normalized
from ..previews.fingerprints import REVISIONS
from ..previews.queue import PreviewQueue
from ._cache import Retained
from .history import RenderHistory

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

PATCHES: Final = Resource[Retained[tuple[int, int, int, float, str, DisplayView, PublishedChart, Quad], tuple[Layer, Layer]]](
    made=lambda _identity: nullcontext(Retained(64)), renewed=Some(lambda held: Retained(held.capacity))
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
        """Returns the chart's image owner and actual shown image, resolving Blender 5.4 Render Viewer images cleanly."""

        def owner(image: bpy.types.Image) -> bpy.types.Image:
            return self.views.marked(identity, image).bind(lambda mark: mark.of).bind(lambda block: option.of_optional(try_downcast(bpy.types.Image, block))).default_value(image)

        return editor_image(context).map(lambda image: (owner(image), image))

    def charted(self, identity: Identity, context: bpy.types.Context) -> Outcome[Option[tuple[bpy.types.Image, PlacedChart, Attached[ChartImage], bpy.types.Image]]]:
        """Returns the shown image's drawn chart, its panorama's chart for a chart view image, `Nothing` while the editor shows no charted image."""

        def held(chart: Attached[ChartImage], image: bpy.types.Image, shown: bpy.types.Image) -> Outcome[Option[tuple[bpy.types.Image, PlacedChart, Attached[ChartImage], bpy.types.Image]]]:
            return self.kept(chart, image).map(
                lambda found: found.filter(lambda kept: chart.struct(image).shown and (kept.placement.panorama is not None) == (image != shown)).map(lambda kept: (image, kept, chart, shown))
            )

        return self.charts.bound(identity).bind(lambda chart: self.shown(identity, context).starmap(lambda image, shown: held(chart, image, shown)).default_value(Ok(NOTHING)))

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

    @staticmethod
    def read(identity: Identity, image: bpy.types.Image, config: PyOpenColorIO.Config) -> Outcome[ImageFile]:
        """Returns normalized associated RGBA from an ordinary image (via zero-temp-scene `render.color.buffers.normalized`) or an explicit completed frame's raw source."""
        return (
            RenderHistory
            .opened(identity, image, config)
            .bind(
                lambda held: held.map(
                    lambda frame: joined(lambda source, encoding: converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, source, source=encoding), frame.source(), frame.source_encoding)
                ).default_with(
                    lambda: (
                        Error(Fault.of(Reason.UNMET, image, member="explicit captured file and pass source"))
                        if image.type in {"RENDER_RESULT", "COMPOSITING", "MULTILAYER"}
                        else normalized(image, config)
                    )
                )
            )
            .map(lambda found: msgspec.structs.replace(found, pixels=rgba(found.pixels)))
        )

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
                Patches(charting=self, identity=identity),
                self.imaged,
                (RenderHistory.signal[identity], HandlerRefresh(handlers=bpy.app.handlers.depsgraph_update_post, ids=(bpy.types.Scene, bpy.types.Image))),
            ),
        )


def reviewed(identity: Identity, image: bpy.types.Image, config: PyOpenColorIO.Config, /) -> Outcome[ImageFile]:
    """Reads an owned completed render's output or a regular image in working space."""
    return RenderHistory.opened(identity, image, config).bind(
        lambda held: held.map(lambda frame: joined(lambda file, encoding: converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, file, source=encoding), frame.read(), frame.encoding)).default_with(
            lambda: normalized(image, config)
        )
    )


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


class Patches(msgspec.Struct, frozen=True, kw_only=True):
    """Part caching the current editor's chart patch fills and reference edges with its active OCIO view."""

    draw_type: ClassVar[DrawType] = "POST_PIXEL"
    charting: Charting
    identity: Identity

    def read(self, _metrics: Metrics, /) -> Outcome[Option[tuple[Layer, Layer]]]:
        """Returns cached patch layers, recomputing when scene revision, chart placement, opacity, or view changes."""
        charting, identity, context, config = self.charting, self.identity, bpy.context, PyOpenColorIO.GetCurrentConfig()
        cache = PATCHES[identity]
        revisions = REVISIONS[identity]
        scene_key = root_in(bpy.types.Scene, context).map(lambda scene: (scene.session_uid, revisions.revision(scene))).default_value((0, 0))

        def layered(image: bpy.types.Image, record: PlacedChart, chart: Attached[ChartImage], shown: bpy.types.Image) -> Outcome[Option[tuple[Layer, Layer]]]:
            opacity = float(chart.struct(image).opacity)

            def computed(quad: Quad, view: DisplayView) -> Outcome[Option[tuple[Layer, Layer]]]:
                placement = msgspec.structs.replace(record.placement, quad=quad, panorama=None)
                key = (*scene_key, shown.session_uid, opacity, config.getCacheID(), view, placement.chart, quad)

                def build() -> Outcome[Option[tuple[Layer, Layer]]]:
                    target = placement.chart.values(config).bind(lambda colors: view.form(config, numpy.asarray(colors, dtype=numpy.float32)))
                    plate = reviewed(identity, shown, config).bind(lambda file: view.form(config, rgba(file.pixels), file.colorspace))
                    return joined(
                        lambda reference, pixels: placement.means(pixels).map(lambda samples: samples.map(lambda pair: cache.put(key, patch_layers(placement, opacity, reference, *pair)))),
                        target,
                        plate,
                    )

                return cache.get(key).map(lambda layers: Ok(Some(layers))).default_with(build)

            return record.placement.viewed.map(lambda quad: editor_view(context, shown, config).bind(lambda view: computed(quad, view))).default_value(Ok(NOTHING))

        return charting.charted(identity, context).bind(lambda found: found.map(lambda held: layered(*held)).default_value(Ok(NOTHING)))

    @staticmethod
    def drawn(state: tuple[Layer, Layer], canvas: Canvas, /) -> None:
        """Draws the cached chart fills then edges through the frame."""
        with Canvas.mapped(framed(canvas.region)):
            fill, edge = state
            fill.drawn(canvas)
            edge.drawn(canvas)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ChartImage", "Charting", "Need", "PlacedChart"]
