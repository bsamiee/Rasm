"""Darkroom tone response: the render-enabled tone and formation entries sampled through the compositor at middle gray across the compositing log window, charted over the Viewer image under a header switch."""

from collections.abc import Generator
from contextlib import contextmanager, nullcontext
from functools import partial
import math
from typing import Annotated, ClassVar, Final

from bl_ui.space_image import IMAGE_HT_header
import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.data import Acquisitions, Handle, Identity, Key, Resource, root_in
from rasm.blender.render import Job, Latest, PreviewFeed, PreviewScene, Rank
from rasm.blender.settings import Attachment
from rasm.blender.ui import Append, AreaQuery, Chart, DrawingPart, GRID, image_type, Label, Layer, Layout, Member, Metrics, overlaid, Property, ruled, Signal, TRACE
from rasm.imaging.color.processors import GRAY
from rasm.imaging.files.buffers import applied
from rasm.records import accumulated, Fault, Outcome, paired, Reason

from ..catalog import tones
from ..effects.formation.display import encoding, formation
from ..render.sampling import Sampling
from .luts import closing, selected

# --- [CONSTANTS] ------------------------------------------------------------------------

_VIEWER: Final = image_type(("COMPOSITING",))

# --- [MODELS] ---------------------------------------------------------------------------


class ResponseChart(bpy.types.PropertyGroup):
    """Screen switch charting the tone response over the Viewer image."""

    shown: Annotated[bool, bpy.props.BoolProperty(name="Tone Response", description="Chart the tone and formation response over the Viewer image")]


class _Request(msgspec.Struct, frozen=True, kw_only=True):
    """Tone response sampling over plot columns, with the compositing log window its levels span and the guide codes of the charted levels."""

    sampling: Sampling
    columns: int
    window: tuple[float, float]
    codes: tuple[float, ...]

    @property
    def centers(self) -> NDArray[numpy.float32]:
        """Plot fractions at the center of each column."""
        return numpy.linspace(0.5 / self.columns, 1.0 - 0.5 / self.columns, self.columns, dtype=numpy.float32)


# --- [SERVICES] -------------------------------------------------------------------------

_LATEST: Final = Resource[Latest[int, _Request, Chart]](made=lambda _identity: nullcontext(Latest()))


class ToneResponse(msgspec.Struct, frozen=True, kw_only=True):
    """Response of the render-enabled entries of `kinds` at middle gray scaled across the compositing log window, closed through the scene view without a formation entry, guided through the encoding view of the formed display, and plotted `units` widget units wide."""

    # --- [STATE]

    kinds: frozenset[Key]
    units: int = 10
    levels: ClassVar[tuple[float, ...]] = (*(GRAY * 2.0**stop for stop in range(-4, 3)), 1.0)
    key: ClassVar[Key] = "tone_response"

    # --- [READOUT]

    def chart(self, identity: Identity, metrics: Metrics) -> Outcome[Option[Chart]]:
        """Charts the context scene's response sampled at the plot columns the interface scale gives, while the context screen shows it."""
        columns = self.units * metrics.unit

        def shown(held: ResponseChart) -> Option[Chart]:
            return (
                root_in(bpy.types.Scene, bpy.context).bind(lambda scene: _LATEST[identity].shown(scene.session_uid)).filter(lambda pair: pair[0].columns == columns).map(lambda pair: pair[1])
                if held.shown
                else NOTHING
            )

        return root_in(bpy.types.Screen, bpy.context).map(lambda screen: _CHARTED.read(identity, screen).map(shown)).default_value(Ok(NOTHING))

    # --- [DEMAND]

    def fed(self, signal: Signal, editors: AreaQuery, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Job, ...]]:
        """Returns sampling per scene of the chart-enabled windows over the editors the chart draws in, equal requests keeping their responses."""
        latest, config, columns = _LATEST[identity], PyOpenColorIO.GetCurrentConfig(), self.units * Metrics.read().unit
        windows = (window for manager in root_in(bpy.types.WindowManager, context).to_list() for window in manager.windows)
        visible = tuple(dict.fromkeys(at.window for at in editors.located(windows)))

        def queued(request: _Request) -> Outcome[tuple[Job, ...]]:
            slot = request.sampling.scene.uid
            changed, token, value = latest.wanting(slot, request, same=lambda prior, wanted: prior == wanted and wanted.sampling.cached)
            return (signal.fired() if changed else Ok(None)).map(
                lambda _: () if value.is_some() else (Job(place=slot, key=token, rank=Rank.SHOWN, run=partial(self.rendered, signal, identity, request, token)),)
            )

        def requested(scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...], window: tuple[float, float], guide: PyOpenColorIO.Processor) -> Outcome[tuple[Job, ...]]:
            codes = tuple(map(float, applied(guide.getDefaultCPUProcessor(), numpy.repeat(numpy.asarray(self.levels, dtype=numpy.float32)[:, None], 3, axis=1)).mean(axis=1)))
            return Sampling.of(config, scene, entries, closing(identity, scene, entries)).bind(lambda sampling: queued(_Request(sampling=sampling, columns=columns, window=window, codes=codes)))

        def prepared(windows: tuple[bpy.types.Window, ...]) -> Outcome[tuple[Job, ...]]:
            active = tuple((scene, entries) for scene in dict.fromkeys(window.scene for window in windows) for entries, left in (selected(identity, scene, Some(self.kinds)),) if entries and not left)
            wanted = frozenset(Handle.of(scene) for scene, _ in active)
            return (signal.fired() if latest.cleared(lambda request: request.sampling.scene not in wanted) else Ok(None)).bind(
                lambda _: (
                    paired(
                        option
                        .of_optional(config.getColorSpace(PyOpenColorIO.ROLE_COMPOSITING_LOG))
                        .map(lambda space: space.getTransform(PyOpenColorIO.COLORSPACE_DIR_FROM_REFERENCE))
                        .bind(
                            lambda transform: (
                                Block
                                .of_seq(tuple(transform) if isinstance(transform, PyOpenColorIO.GroupTransform) else (transform,))
                                .choose(lambda member: option.of_optional(try_downcast(PyOpenColorIO.AllocationTransform, member)))
                                .try_head()
                            )
                        )
                        .map(PyOpenColorIO.AllocationTransform.getVars)
                        .map(lambda bounds: (bounds[0] - math.log2(GRAY), bounds[1] - math.log2(GRAY)))
                        .to_result_with(partial(Fault.of, Reason.ABSENT, PyOpenColorIO.ROLE_COMPOSITING_LOG, member=PyOpenColorIO.AllocationTransform)),
                        accumulated(encoding(identity, scene, config).map(lambda found: found[1]) for scene, _ in active),
                    ).bind(
                        lambda parts: accumulated(requested(scene, entries, parts[0], guide) for (scene, entries), guide in zip(active, parts[1])).map(
                            lambda batches: tuple(job for jobs in batches for job in jobs)
                        )
                    )
                    if active
                    else Ok(())
                )
            )

        return accumulated(_CHARTED.read(identity, window.screen).map(lambda held: held.shown) for window in visible).bind(
            lambda shown: prepared(tuple(window for window, on in zip(visible, shown) if on))
        )

    @staticmethod
    def rendered(signal: Signal, identity: Identity, request: _Request, token: object) -> Outcome[None]:
        """Samples the request's levels through its entries and publishes the response while the request stays wanted."""
        low, high = request.window
        levels = (GRAY * numpy.exp2(low + (high - low) * request.centers)).astype(numpy.float32)

        def plotted(values: NDArray[numpy.float32]) -> Chart:
            return Chart(
                width=float(request.columns),
                height=request.columns * 0.5,
                layers=(
                    Layer.of("LINES", ruled((), request.codes), GRID),
                    Layer.of("LINE_STRIP", numpy.column_stack((request.centers, values[0, :, :3].mean(axis=1))), TRACE, blend="ADDITIVE", width=1.5),
                ),
                labels=tuple(Label(text=f"{level:.2%}", x=0.0, y=code) for level, code in zip(ToneResponse.levels, request.codes)),
                caption=(bpy.path.display_name(ToneResponse.key),),
            )

        return (
            request.sampling
            .sampled(identity, numpy.repeat(levels[None, :, None], 3, axis=2))
            .map(plotted)
            .bind(lambda chart: signal.fired() if _LATEST[identity].published(request.sampling.scene.uid, token, chart) else Ok(None))
        )

    # --- [REGISTRATION]

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Holds the request cell, the screen switch, the queue feed, the chart over the Viewer image refreshed by its signal and switch, and the invalidations of requests covering uncached content."""
        signal = Signal()
        overlay = overlaid(DrawingPart(read=partial(self.chart, identity), drawn=Chart.drawn), _VIEWER, (signal, (ResponseChart, "shown")))
        with Latest.invalidating(identity, _LATEST, lambda request, _scene: not request.sampling.cached, signal.fired) as lifecycle:
            yield Ok((*lifecycle, _CHARTED, PreviewScene(), PreviewFeed(feed=partial(self.fed, signal, overlay.drawing.area)), overlay))


# --- [COMPOSITION] ----------------------------------------------------------------------

_CHARTED: Final = Attachment(key=ToneResponse.key, form=ResponseChart, owner=bpy.types.Screen)
rows: Final = (
    ToneResponse(kinds=frozenset(row.kind for row in (*tones, formation))),
    Append(target=IMAGE_HT_header, rows=(Layout(rows=(Property(target=Member(root=_CHARTED, path=("shown",)), keywords={"icon_only": True}, icon=Some("GRAPH")),), visible=Some(_VIEWER)),)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["rows"]
