"""Darkroom render review: the last render's luminance histogram, chromaticity, and clipping tints over Render Result switched per screen, and the render history browsed as the before frame of a compare in the render view's Sidebar tab."""

from collections.abc import Callable
from contextlib import nullcontext
from functools import cache, cached_property, lru_cache, partial
from typing import Annotated, ClassVar, Final

from bl_ui.space_image import IMAGE_HT_header, IMAGE_PT_render_slots, IMAGE_PT_view_histogram
import bpy
from expression import NOTHING, Ok, Option, option, Some
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.commands import Chord, Keymap, Placement
from rasm.blender.data import Acquisitions, annotated, Declaration, Handle, Identity, Resource, retained
from rasm.blender.render import CompletedRender, Consume, EXPOSURE, HistoryBrowser, ResultRead
from rasm.blender.settings import Attachment
from rasm.blender.ui import (
    Append,
    Beside,
    Chart,
    chromaticity,
    Color,
    coverage,
    DrawingPart,
    even,
    histogram,
    Icon,
    Layout,
    Masks,
    Member,
    Metrics,
    Mode,
    overlaid,
    Panel,
    Property,
    RenderView,
    RESULT,
    Section,
    Separator,
    Signal,
    Texture,
)
from rasm.imaging.analysis.metering import Clipping
from rasm.imaging.color.processors import converted_image, DisplayView
from rasm.imaging.files.images import ImageFile
from rasm.records import accumulated, combined, Outcome, paired

from ..effects.formation.display import current_view
from ..effects.grade.exposure import gain

# --- [MODELS] ---------------------------------------------------------------------------


class Charted(bpy.types.PropertyGroup):
    """Render Result chart switches of one screen: the last render's outlines and the written file's clipping tints."""

    outline: Annotated[bool, bpy.props.BoolProperty(name="Outline", description="Last render's scene-linear luminance outline", default=True)]
    chromaticity: Annotated[bool, bpy.props.BoolProperty(name="Chromaticity", description="Last render's chromaticity with working and display gamuts")]
    low: Annotated[bool, bpy.props.BoolProperty(name="Low Clip", description="Tint pixels at the written file's lowest code")]
    high: Annotated[bool, bpy.props.BoolProperty(name="High Clip", description="Tint pixels at the written file's highest code")]


class _Frames(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Last render's tagged final image, captured encoding and view, and optional written-code clipping."""

    source: ImageFile
    encoding: Outcome[Option[PyOpenColorIO.Processor]]
    view: DisplayView
    codes: Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]]
    slot: int | None

    @cached_property
    def chart(self) -> Callable[[Metrics, str, Callable[[Metrics, PyOpenColorIO.Config, NDArray[numpy.float32], DisplayView], Outcome[Chart]]], Outcome[Chart]]:
        """Charts and native batches owned by this frame's lifetime."""
        linear = lru_cache(maxsize=1)(
            lambda _config_id: self.encoding.bind(lambda source: converted_image(PyOpenColorIO.GetCurrentConfig(), PyOpenColorIO.ROLE_SCENE_LINEAR, self.source, source=source))
        )
        return lru_cache()(lambda metrics, config_id, plot: linear(config_id).bind(lambda file: plot(metrics, PyOpenColorIO.GetCurrentConfig(), file.pixels, self.view)))

    @cached_property
    def textures(self) -> Outcome[tuple[Callable[[], Outcome[gpu.types.GPUTexture]], ...]]:
        """Uploads each clipping mask when drawing first selects it."""

        def uploaded(channels: NDArray[numpy.bool]) -> Callable[[], Outcome[gpu.types.GPUTexture]]:
            return cache(lambda: coverage(numpy.any(channels, axis=-1).astype(numpy.float32)))

        return self.codes.map(lambda codes: codes.map(Clipping.of).map(lambda clip: (uploaded(clip.low_channels), uploaded(clip.high_channels))).default_value(()))


# --- [SERVICES] -------------------------------------------------------------------------

_FRAMES: Final = Resource[dict[Handle[bpy.types.Scene], _Frames]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _frames: {}))
_SIGNAL: Final = Resource[Signal](made=lambda _identity: nullcontext(Signal()))


def shown_slot(scene: bpy.types.Scene, image: bpy.types.Image | None) -> int | None:
    """Identity of the selected slot when the editor shows this scene's native result."""
    match image:
        case bpy.types.Image(type="RENDER_RESULT") as result if result == scene.render_image:
            return option.of_optional(result.render_slots.active).map(bpy.types.RenderSlot.as_pointer).to_optional()
        case _:
            return None


class FrameCharts(msgspec.Struct, frozen=True, kw_only=True):
    """Each scene's last render charted and tinted where its written file clips over Render Result, switched per screen, low codes tinted `under` under the `low` toggle and high codes `over` under `high`."""

    # --- [STATE]

    low: Icon = "TRIA_LEFT"
    high: Icon = "TRIA_RIGHT"
    under: Color = (0.0, 0.0, 1.0, 1.0)
    over: Color = (1.0, 0.0, 0.0, 1.0)
    switches: ClassVar[Attachment[Charted]] = Attachment(key="charts", form=Charted, owner=bpy.types.Screen)
    prerequisites: ClassVar[tuple[Declaration, ...]] = (switches, _FRAMES, _SIGNAL)

    # --- [FRAMES]

    @staticmethod
    def captured(identity: Identity, scene: bpy.types.Scene, _config: PyOpenColorIO.Config) -> Outcome[Consume]:
        """Captures the review view before retaining the completed frame's source and written codes."""
        handle = Handle.of(scene)

        def kept(view: DisplayView, completed: CompletedRender) -> Outcome[Option[str]]:
            def published(file: ImageFile) -> None:
                frames = _FRAMES[identity]
                retained(frames, bpy.data.scenes)
                frames[handle] = _Frames(source=file, encoding=completed.encoding, view=view, codes=completed.codes, slot=completed.slot)

            return completed.read().map(published).bind(lambda _: _SIGNAL[identity].fired()).map(lambda _: NOTHING)

        return current_view(identity, scene).map(lambda view: partial(kept, view))

    @staticmethod
    def read[S](identity: Identity, on: Callable[[Charted], bool], drawn: Callable[[Charted, _Frames], Outcome[Option[S]]]) -> Outcome[Option[S]]:
        """Reads the context scene's last render through `drawn` while the context screen's switches hold `on`, `Nothing` before its first render."""
        frames = _FRAMES[identity]
        match bpy.context.screen, bpy.context.scene, bpy.context.space_data:
            case bpy.types.Screen() as screen, bpy.types.Scene() as scene, bpy.types.SpaceImageEditor(image=image) if (slot := shown_slot(scene, image)) is not None:
                return FrameCharts.switches.read(identity, screen).bind(
                    lambda switches: (
                        Some(switches)
                        .filter(on)
                        .bind(lambda held: option.of_optional(frames.get(Handle.of(scene))).filter(lambda frame: frame.slot == slot).map(partial(drawn, held)))
                        .default_value(Ok(NOTHING))
                    )
                )
            case _:
                return Ok(NOTHING)

    # --- [CHARTS]

    def charted(self, identity: Identity, on: Callable[[Charted], bool], chart: Callable[[Metrics, PyOpenColorIO.Config, NDArray[numpy.float32], DisplayView], Outcome[Chart]]) -> DrawingPart[Chart]:
        """Reads a chart of the shown last render while its switch is on."""
        return DrawingPart(
            drawn=Chart.drawn, read=lambda metrics: self.read(identity, on, lambda _switches, frame: frame.chart(metrics, PyOpenColorIO.GetCurrentConfig().getCacheID(), chart).map(Some))
        )

    def tinted(self, switches: Charted, frame: _Frames) -> Outcome[Option[tuple[Texture[Color], ...]]]:
        """Returns the clipping tints the switches turn on over a last render, `Nothing` while its written file holds no codes."""
        return frame.textures.bind(
            lambda builders: accumulated(paired(builder(), Ok(color)) for builder, color, on in zip(builders, (self.under, self.over), (switches.low, switches.high)) if on)
        ).map(lambda tints: Some(tints).filter(bool))

    # --- [SECTIONS]

    @property
    def clips(self) -> Layout:
        """Icon clipping toggles under a line, drawn while the editor shows Render Result."""
        return Layout(
            rows=(
                Separator(keywords={"type": "LINE"}),
                Layout(
                    rows=tuple(Property(target=Member(root=self.switches, path=(name,)), keywords={"icon_only": True}, icon=Some(icon)) for name, icon in (("low", self.low), ("high", self.high))),
                    container=Some(even),
                ),
            ),
            visible=Some(RESULT),
        )

    @property
    def section(self) -> Section:
        """Chart switches section, inactive for another image."""
        return Section(key=self.switches.key, rows=tuple(Property(target=Member(root=self.switches, path=(name,))) for name in ("outline", "chromaticity")), condition=Some(RESULT))

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Returns the render read, both charts, the clipping masks, and their O and U keys."""
        refreshes = (_SIGNAL[identity], *((self.switches, name) for name in annotated(Charted)))
        return self.switches.bound(identity).map(
            lambda attached: (
                ResultRead(capture=partial(self.captured, identity), codes=True),
                overlaid(self.charted(identity, lambda held: held.outline, partial(histogram, stops=(EXPOSURE.hard_min, EXPOSURE.hard_max))), RESULT, refreshes),
                overlaid(self.charted(identity, lambda held: held.chromaticity, chromaticity), RESULT, refreshes),
                overlaid(Masks(read=lambda _metrics: self.read(identity, lambda held: held.low or held.high, self.tinted)), RESULT, refreshes),
                Keymap(
                    keymap="Image",
                    bindings=tuple((chord, Placement.context(bpy.ops.wm.context_toggle, ("screen", attached.name, name))) for chord, name in ((Chord(type="O"), "high"), (Chord(type="U"), "low"))),
                ),
            )
        )


# --- [COMPOSITION] ----------------------------------------------------------------------

_charts: Final = FrameCharts()
scopes: Final = _charts.section
history: Final = HistoryBrowser(icon="SPLIT_VERTICAL", view=lambda identity, scene: combined(DisplayView.exposed, current_view(identity, scene), gain(identity, scene)))
rows: Final = (
    _charts,
    Append(target=IMAGE_PT_view_histogram, rows=(_charts.clips,)),
    Panel(section=scopes, at=Beside(IMAGE_PT_view_histogram)),
    history,
    RenderView(at=Beside(IMAGE_PT_render_slots)),
    Keymap(
        keymap="Image",
        bindings=(
            (Chord(type="Y"), Placement(history.compare.showing, {"mode": Mode.SIDE_BY_SIDE.name})),
            (Chord(type="Y", shift=1), Placement(history.compare.showing, {"mode": Mode.VERTICAL_WIPE.name})),
            (Chord(type="W"), Placement(history.compare.showing, {"mode": Mode.HORIZONTAL_WIPE.name})),
            (Chord(type="BACK_SLASH"), Placement(history.compare.showing, {"mode": Mode.OFF.name})),
            (Chord(type="W", alt=1), Placement(history.compare.mirroring)),
            (Chord(type="RET"), Placement(history.compare.swapping)),
            (Chord(type="D", shift=1), Placement.context(bpy.ops.wm.context_toggle, ("scene", "render", "use_compositing"))),
        ),
    ),
    Append(target=IMAGE_HT_header, rows=history.compare.header),
    Panel(section=history.section(), at=Beside(IMAGE_PT_render_slots)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["history", "rows", "scopes", "shown_slot"]
