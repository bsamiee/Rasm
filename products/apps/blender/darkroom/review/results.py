"""Darkroom render review: cached off-draw scopes (StopHistogram, Vectorscope, Chromaticity), clipping tints, whole-stop luminance contours, hold-Original modal preview, cursor Loupe shader, Image Editor chrome toggle, and render history compare."""

from collections.abc import Callable, Mapping
from contextlib import nullcontext
from functools import cache, cached_property, partial
from operator import delitem
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, TYPE_CHECKING

from bl_ui.space_image import IMAGE_HT_header, IMAGE_PT_render_slots, IMAGE_PT_view_histogram
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.commands.keymaps import Chord, Keymap
from rasm.blender.commands.modal import Modal, Travel
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator
from rasm.blender.commands.placements import Placement
from rasm.blender.data.ids.ids import Handle
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import Acquisitions, Declaration, Resource, Subscription
from rasm.blender.data.rna.conditions import Setting
from rasm.blender.data.rna.descriptors import Descriptor, Value, written
from rasm.blender.data.rna.enums import enum_choices
from rasm.blender.data.rna.paths import RnaPath, root_in, rooted
from rasm.blender.data.rna.properties import annotated
from rasm.blender.data.rna.snapshots import assigned, Snapshot
from rasm.blender.render.color.spaces import current_view, file_colorspace, NO_LOOK
from rasm.blender.render.outputs.frames import CompletedRender, Consume
from rasm.blender.render.outputs.results import ResultRead
from rasm.blender.render.previews.queue import PreviewQueue
from rasm.blender.render.review.scopes import ScopeKind, ScopeOverlay, ScopeSample
from rasm.blender.render.review.viewer import HistoryBrowser
from rasm.blender.settings.attachments import Attachment
from rasm.blender.ui.drawing.canvas import Align, ColorTransfer, image_transfer, programs
from rasm.blender.ui.drawing.handlers import CursorOverlay, Drawing, DrawingPart, Signal
from rasm.blender.ui.elements.menus import Append
from rasm.blender.ui.elements.panels import Beside, Panel
from rasm.blender.ui.images.compare import Mode
from rasm.blender.ui.images.views import coverage, image_editor, Masks, overlaid, RenderView, RESULT
from rasm.blender.ui.layout.members import Member
from rasm.blender.ui.layout.rows import even, Layout, Property, Separator
from rasm.blender.ui.layout.sections import Section
from rasm.blender.ui.resources.icons import Icon
from rasm.blender.ui.resources.previews import image_texture, Texture, uploaded
from rasm.blender.ui.resources.theme import Color, Metrics
from rasm.blender.ui.screens.areas import AreaQuery, AreaRef, Located, reached, render_viewer_image
from rasm.imaging.analysis.metering import ClippedCounts, Clipping, Samples
from rasm.imaging.color.processors import converted_image, DisplayView, GRAY
from rasm.imaging.files.buffers import rgba
from rasm.imaging.files.images import ImageFile
from rasm.records.faults import accumulated, combined, Fault, Outcome, paired, Reason

from ..catalog import effect_chain
from ..effects.grade.exposure import gain
from .loupe import loupe_program, LoupeState, LoupeZoom

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type SlotKey = tuple[str, str]
type ChromeFlags = tuple[bool, bool, bool, bool]


# --- [CONSTANTS] ------------------------------------------------------------------------

IMAGE_SPACE: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("IMAGE_EDITOR",))
IMAGE_AREA: Final = AreaQuery(space=bpy.types.SpaceImageEditor, ui_type=Some("IMAGE_EDITOR"))
NEUTRAL_VIEW_VALUES: Final[Mapping[RnaPath, Value]] = MappingProxyType({
    ("view_settings", "look"): NO_LOOK,
    ("view_settings", "exposure"): 0.0,
    ("view_settings", "gamma"): 1.0,
    ("view_settings", "use_white_balance"): False,
    ("view_settings", "use_curve_mapping"): False,
})
ORIGINAL_VIEW_DESCRIPTORS: Final = tuple(Descriptor.of(bpy.types.Scene, path, bpy.types.Property) for path in NEUTRAL_VIEW_VALUES)
LOUPE_CYCLE: Final[tuple[str, ...]] = tuple(member.name for member in LoupeZoom)

# --- [MODELS] ---------------------------------------------------------------------------


class Charted(bpy.types.PropertyGroup):
    """Render Result scope, clipping, stop-contour, and cursor loupe switches of one screen."""

    histogram: Annotated[bool, bpy.props.BoolProperty(name="Stop Histogram", description="Last render's working-space exposure stop histogram", default=True)]
    vectorscope: Annotated[bool, bpy.props.BoolProperty(name="Vectorscope", description="Last render's working-space Cb/Cr vectorscope")]
    chromaticity: Annotated[bool, bpy.props.BoolProperty(name="Chromaticity", description="Last render's chromaticity with working and display gamuts")]
    contours: Annotated[bool, bpy.props.BoolProperty(name="Stop Contours", description="Whole-stop floor(log2(Y/0.18)) contour lines over Render Result")]
    low: Annotated[bool, bpy.props.BoolProperty(name="Low Clip", description="Tint pixels at the written file's lowest code")]
    high: Annotated[bool, bpy.props.BoolProperty(name="High Clip", description="Tint pixels at the written file's highest code")]
    loupe: Annotated[bool, bpy.props.BoolProperty(name="Loupe", description="Circular pixel loupe at the cursor in the Image Editor")]
    loupe_zoom: Annotated[str, bpy.props.EnumProperty(name="Loupe Zoom", description="Pixel magnification inside the cursor loupe", items=enum_choices(LoupeZoom))]


class CapturedFrame(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Last render's captured frame keyed by `(image.name_full, render_slot)`, with off-draw linear buffers, clipping masks, and stop-contour mask."""

    scene: Handle[bpy.types.Scene]
    source: ImageFile
    working: str
    linear: NDArray[numpy.float32]
    ungraded: Option[NDArray[numpy.float32]]
    view: DisplayView
    clip_masks: Outcome[Option[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]]
    clipped: Outcome[ClippedCounts]
    contour_mask: Outcome[NDArray[numpy.float32]]

    @cached_property
    def clip_textures(self) -> Outcome[tuple[Callable[[], Outcome[gpu.types.GPUTexture]], ...]]:
        """Uploads each precomputed clipping coverage mask once on first draw."""

        def uploaded_mask(mask: NDArray[numpy.float32]) -> Callable[[], Outcome[gpu.types.GPUTexture]]:
            return cache(partial(coverage, mask))

        return self.clip_masks.map(lambda held: held.map(lambda pair: (uploaded_mask(pair[0]), uploaded_mask(pair[1]))).default_value(()))

    @cached_property
    def contour_texture(self) -> Callable[[], Outcome[gpu.types.GPUTexture]]:
        """Uploads the precomputed whole-stop contour mask once on first draw."""
        return cache(lambda: self.contour_mask.bind(coverage))

    @cached_property
    def display_texture(self) -> Callable[[], Outcome[gpu.types.GPUTexture]]:
        """Uploads display-formed RGBA16F texture once when the cursor loupe falls back to the captured frame."""
        return cache(lambda: self.view.form(PyOpenColorIO.GetCurrentConfig(), rgba(self.linear), self.working).bind(uploaded))


class StageRestore(msgspec.Struct, frozen=True, kw_only=True):
    """Rollback state restoring native Blender 5.4 `SpaceImageEditor.render_stage`."""

    area: Option[AreaRef]
    prior: "rna_enums.SpaceImageRenderStageItems"


class ViewRestore(msgspec.Struct, frozen=True, kw_only=True):
    """Guarded fallback rollback restoring static-image scene `ColorManagedViewSettings`."""

    area: Option[AreaRef]
    scene: Handle[bpy.types.Scene]
    prior: Snapshot


type OriginalRestore = StageRestore | ViewRestore


# --- [STATE] ----------------------------------------------------------------------------

FRAMES: Final = Resource[dict[SlotKey, CapturedFrame]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _frames: {}))
SIGNAL: Final = Resource[Signal](made=lambda _identity: nullcontext(Signal()))
CHROME_STATE: Final = Resource[dict[AreaRef, ChromeFlags]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _held: {}))

# --- [OPERATIONS] -----------------------------------------------------------------------


def working_space_name(config: PyOpenColorIO.Config) -> str:
    """Resolves Blender 5.4 `bpy.data.colorspace.working_space` in `config`, falling back to `ROLE_SCENE_LINEAR`."""
    return file_colorspace().working.space_name(config).default_value(PyOpenColorIO.ROLE_SCENE_LINEAR)


def shown_slot(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor) -> SlotKey | None:
    """Stable `(image.name_full, space.render_slot)` key when the editor shows this scene's native render result."""
    match render_viewer_image(scene, space).to_optional():
        case bpy.types.Image(type="RENDER_RESULT") as result if result == scene.render_image:
            active_name = option.of_optional(result.render_slots.active).map(lambda slot: slot.name).default_value("")
            return (result.name_full, space.render_slot or active_name)
        case _:
            return None


def captured_slot(scene: bpy.types.Scene, completed: CompletedRender) -> Option[SlotKey]:
    """Resolves `(image.name_full, slot_name)` for a completed render."""

    def slot_name(result: bpy.types.Image) -> Option[str]:
        match completed.slot_name, completed.slot:
            case str(name), _:
                return Some(name)
            case None, int(index) if 0 <= index < len(result.render_slots):
                return Some(result.render_slots[index].name)
            case _:
                return NOTHING

    return option.of_optional(scene.render_image).bind(lambda result: slot_name(result).map(lambda name: (result.name_full, name)))


def active_slot_key(scene: bpy.types.Scene) -> Option[SlotKey]:
    """Resolves the active `(image.name_full, slot)` key for `scene` from its visible Image Editor or `scene.render_image`."""
    match bpy.context.space_data:
        case bpy.types.SpaceImageEditor() as space if bpy.context.scene == scene and (direct := shown_slot(scene, space)) is not None:
            return Some(direct)
        case _:
            pass
    windows = (window for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for window in manager.windows if window.scene == scene)
    editor_key = option.of_optional(
        next(
            (key for at in image_editor(RESULT).located(windows) if isinstance(at.area.spaces.active, bpy.types.SpaceImageEditor) and (key := shown_slot(scene, at.area.spaces.active)) is not None),
            None,
        )
    )
    return editor_key.or_else_with(lambda: option.of_optional(scene.render_image).bind(lambda result: option.of_optional(result.render_slots.active).map(lambda slot: (result.name_full, slot.name))))


def stop_contour_mask(samples: Samples, covered: NDArray[numpy.bool], /) -> NDArray[numpy.float32]:
    """Marks edges where neighboring covered pixels cross a whole-stop threshold."""
    luminance = numpy.where(covered, numpy.maximum(samples.luminance, Samples.floor), Samples.floor)
    stops = numpy.floor(numpy.log2(luminance / GRAY))
    rows = numpy.pad(covered[1:, :] & (stops[1:, :] != stops[:-1, :]), ((0, 1), (0, 0)))
    columns = numpy.pad(covered[:, 1:] & (stops[:, 1:] != stops[:, :-1]), ((0, 0), (0, 1)))
    return numpy.asarray(covered & (rows | columns), dtype=numpy.float32)


def clipping(identity: Identity, context: bpy.types.Context) -> Option[ClippedCounts]:
    """Returns cached clipping statistics for the shown render slot."""
    match context.scene:
        case bpy.types.Scene() as scene:
            return (
                active_slot_key(scene)
                .bind(lambda key: option.of_optional(FRAMES[identity].get(key)))
                .filter(lambda frame: frame.scene == Handle.of(scene))
                .bind(lambda frame: frame.clipped.to_option())
            )
        case _:
            return NOTHING


def clipping_masks(codes: NDArray[numpy.uint8 | numpy.uint16]) -> tuple[NDArray[numpy.float32], NDArray[numpy.float32]]:
    """Computes off-draw low and high union clipping masks from written integer codes."""
    clip = Clipping.of(codes)
    return (numpy.any(clip.low_channels, axis=-1).astype(numpy.float32), numpy.any(clip.high_channels, axis=-1).astype(numpy.float32))


def begin_original(context: bpy.types.Context, _travel: Travel) -> Outcome[OriginalRestore]:
    """Switches a 5.4 Render Viewer to `'LAYERS'`, or neutralizes scene view settings as a guarded fallback for static images."""

    def entered(at: Located, space: bpy.types.SpaceImageEditor) -> Outcome[OriginalRestore]:
        def redrawn(state: OriginalRestore, /) -> OriginalRestore:
            at.area.tag_redraw()
            return state

        match space.image:
            case _ if (space.is_render_viewer or space.has_render_stages) and not space.is_property_readonly("render_stage"):
                prior = StageRestore(area=at.ref, prior=space.render_stage)
                return written(space, ("render_stage",), "LAYERS").map(lambda _: redrawn(prior))
            case None:
                return Error(Fault.of(Reason.ABSENT, space, member="image"))
            case _:
                return rooted(bpy.types.Scene, context).bind(
                    lambda scene: Snapshot.capture(scene, Some(ORIGINAL_VIEW_DESCRIPTORS), inactive=True).bind(
                        lambda prior: assigned(scene, NEUTRAL_VIEW_VALUES).map(lambda _: redrawn(ViewRestore(area=at.ref, scene=Handle.of(scene), prior=prior)))
                    )
                )

    return combined(lambda at, space: (at, space), Located.current(context), rooted(bpy.types.SpaceImageEditor, context)).bind(lambda pair: entered(*pair))


def handle_original(_context: bpy.types.Context, state: OriginalRestore, event: bpy.types.Event) -> Outcome[tuple[OriginalRestore, "rna_enums.OperatorReturnItems"]]:
    """Keeps original preview active while backslash is held and exits cleanly on release, cancel, or window deactivation."""
    match event.type, event.value:
        case "BACK_SLASH", "RELEASE":
            return Ok((state, "FINISHED"))
        case ("ESC" | "RIGHTMOUSE", "PRESS") | ("WINDOW_DEACTIVATE", _):
            return Ok((state, "CANCELLED"))
        case _:
            return Ok((state, "RUNNING_MODAL"))


def restore_original(state: OriginalRestore) -> Outcome[None]:
    """Restores the prior `SpaceImageEditor.render_stage` or guarded static-image view snapshot."""
    match state:
        case StageRestore(area=ref, prior=stage):
            return reached(
                ref,
                lambda live: (
                    option
                    .of_optional(try_downcast(bpy.types.SpaceImageEditor, live.area.spaces.active))
                    .map(lambda space: written(space, ("render_stage",), stage).map(lambda _: live.area.tag_redraw()))
                    .default_value(Ok(None))
                ),
            )
        case ViewRestore(area=ref, scene=handle, prior=snapshot):
            return handle.resolve().bind(lambda scene: snapshot.apply(scene).outcome).map(lambda _: seq.iter(lambda live: live.area.tag_redraw())(ref.bind(Located.resolve).to_list()))


@Operator.of(Empty, condition=Some(IMAGE_SPACE), options=frozenset(), invoke=Some(Modal(begin=begin_original, event=Some(handle_original), release=Some(restore_original))))
def hold_original(_call: Call[Empty]) -> Outcome[Answer]:
    """Hold backslash to preview the uncomposited original render layer or ungraded static image."""
    return Ok(Done())


@Operator.of(Empty, condition=Some(IMAGE_SPACE), options=frozenset())
def cycle_loupe(call: Call[Empty]) -> Outcome[Answer]:
    """Enable the cursor loupe and cycle magnification 1:1 -> 2:1 -> 4:1 -> Off."""

    def cycled(screen: bpy.types.Screen, held: Charted) -> Outcome[Answer]:
        next_index = 0 if not held.loupe else (LOUPE_CYCLE.index(held.loupe_zoom) + 1 if held.loupe_zoom in LOUPE_CYCLE else 1)
        enabled, zoom = (True, LOUPE_CYCLE[next_index]) if next_index < len(LOUPE_CYCLE) else (False, LOUPE_CYCLE[0])
        note = f"Loupe {LoupeZoom[zoom].caption}" if enabled else "Loupe Off"
        return (
            assigned(held, {("loupe",): enabled, ("loupe_zoom",): zoom})
            .bind(lambda _: SIGNAL[call.identity].fired())
            .map(lambda _: (seq.iter(lambda area: area.tag_redraw())(screen.areas), Done(notes=(("INFO", note),)))[1])
        )

    return rooted(bpy.types.Screen, call.context).bind(lambda screen: FrameCharts.switches.read(call.identity, screen).bind(partial(cycled, screen)))


@Operator.of(Empty, condition=Some(IMAGE_SPACE), options=frozenset())
def toggle_chrome(call: Call[Empty]) -> Outcome[Answer]:
    """Toggle Image Editor header, toolbar, sidebar, and tool header while preserving prior visibility per area."""

    def toggled(at: Located, space: bpy.types.SpaceImageEditor) -> Outcome[Answer]:
        match at.ref:
            case Some(ref):
                saved = CHROME_STATE[call.identity]
                current = (space.show_region_header, space.show_region_toolbar, space.show_region_ui, space.show_region_tool_header)
                visible = any(current)
                desired: ChromeFlags = (False, False, False, False) if visible else saved.get(ref, (True, False, True, False))

                def completed(_: None) -> Answer:
                    match visible:
                        case True:
                            saved[ref] = current
                        case False:
                            saved.pop(ref, None)
                    at.area.tag_redraw()
                    return Done()

                members = ("show_region_header", "show_region_toolbar", "show_region_ui", "show_region_tool_header")
                return assigned(space, {(member,): flag for member, flag in zip(members, desired, strict=True)}).map(completed)
            case _:
                return Error(Fault.of(Reason.ABSENT, at.area, member="AreaRef"))

    return combined(lambda at, space: (at, space), Located.current(call.context), rooted(bpy.types.SpaceImageEditor, call.context)).bind(lambda pair: toggled(*pair))


# --- [SERVICES] -------------------------------------------------------------------------


class FrameCharts(msgspec.Struct, frozen=True, kw_only=True):
    """Captured render scopes via `ScopeOverlay`, off-draw clipping and whole-stop contour masks, and the `CursorOverlay` pixel loupe."""

    # --- [STATE]

    low: Icon = "TRIA_LEFT"
    high: Icon = "TRIA_RIGHT"
    under: Color = (0.0, 0.0, 1.0, 1.0)
    over: Color = (1.0, 0.0, 0.0, 1.0)
    contour: Color = (1.0, 0.85, 0.15, 0.85)
    switches: ClassVar[Attachment[Charted]] = Attachment(key="charts", form=Charted, owner=bpy.types.Screen)
    prerequisites: ClassVar[tuple[Declaration, ...]] = (switches, FRAMES, SIGNAL, CHROME_STATE, programs(loupe_program.cache_clear), PreviewQueue())

    # --- [FRAMES]

    @staticmethod
    def captured(identity: Identity, scene: bpy.types.Scene, config: PyOpenColorIO.Config) -> Outcome[Consume]:
        """Captures view, working-space linear pixels, optional ungraded source, clipping masks, and stop-contour mask off-draw."""
        handle = Handle.of(scene)
        working = working_space_name(config)

        def kept(view: DisplayView, completed: CompletedRender) -> Outcome[Option[str]]:
            def published(file: ImageFile, linear_file: ImageFile) -> Outcome[None]:
                match captured_slot(scene, completed):
                    case Some(slot_key):
                        frames = FRAMES[identity]
                        live_scenes = frozenset(Handle.of(item) for item in bpy.data.scenes)
                        seq.iter(partial(delitem, frames))(tuple(key for key, held in frames.items() if held.scene not in live_scenes))
                        ungraded = (
                            completed
                            .source()
                            .bind(lambda raw_file: completed.source_encoding.bind(lambda proc: converted_image(config, working, raw_file, source=proc)))
                            .map(lambda held: held.pixels)
                            .to_option()
                            if completed.raw.is_some()
                            else NOTHING
                        )
                        clips = completed.codes.map(lambda held: held.map(clipping_masks))
                        measured = Samples.of(config, linear_file.pixels, working=working).map(lambda samples: (samples, samples.finite))
                        clipped = measured.map(lambda held: ClippedCounts.of(held[0].color[held[1]], 0.0, 1.0))
                        contours = measured.map(lambda held: stop_contour_mask(*held))
                        frames[slot_key] = CapturedFrame(
                            scene=handle, source=file, working=working, linear=linear_file.pixels, ungraded=ungraded, view=view, clip_masks=clips, clipped=clipped, contour_mask=contours
                        )
                        PreviewQueue.invalidate(identity, scene=scene)
                        return SIGNAL[identity].fired()
                    case _:
                        return Ok(None)

            return completed.read().bind(lambda file: completed.encoding.bind(lambda proc: converted_image(config, working, file, source=proc)).bind(partial(published, file))).map(lambda _: NOTHING)

        return current_view(identity, scene, reader=effect_chain.view).map(lambda view: partial(kept, view))

    @staticmethod
    def read[S](identity: Identity, on: Callable[[Charted], bool], drawn: Callable[[Charted, CapturedFrame], Outcome[Option[S]]]) -> Outcome[Option[S]]:
        """Reads the shown render slot's captured frame through `drawn` while the context screen holds `on`, `Nothing` before capture."""
        frames = FRAMES[identity]
        match bpy.context.screen, bpy.context.scene, bpy.context.space_data:
            case bpy.types.Screen() as screen, bpy.types.Scene() as scene, bpy.types.SpaceImageEditor() as space if (slot := shown_slot(scene, space)) is not None:
                return FrameCharts.switches.read(identity, screen).bind(
                    lambda switches: (
                        Some(switches)
                        .filter(on)
                        .bind(lambda held: option.of_optional(frames.get(slot)).filter(lambda frame: frame.scene == Handle.of(scene)).map(partial(drawn, held)))
                        .default_value(Ok(NOTHING))
                    )
                )
            case _:
                return Ok(NOTHING)

    @staticmethod
    def scope_sample(identity: Identity, scene: bpy.types.Scene) -> Outcome[Option[ScopeSample]]:
        """Supplies precomputed working-space linear buffers from the captured slot to `ScopeOverlay` off-draw."""
        handle = Handle.of(scene)
        return Ok(
            active_slot_key(scene)
            .bind(lambda key: option.of_optional(FRAMES[identity].get(key)))
            .filter(lambda frame: frame.scene == handle)
            .map(lambda frame: (frame.ungraded.default_value(frame.linear), Some(frame.linear) if frame.ungraded.is_some() else NOTHING, frame.working))
        )

    @staticmethod
    def switch_enabled(predicate: Callable[[Charted], bool], identity: Identity, screen: bpy.types.Screen) -> Outcome[bool]:
        """Reads a per-screen scope switch for `ScopeOverlay`."""
        return FrameCharts.switches.read(identity, screen).map(predicate)

    # --- [OVERLAYS]

    def tinted(self, switches: Charted, frame: CapturedFrame) -> Outcome[Option[tuple[Texture[Color], ...]]]:
        """Returns active clipping and whole-stop contour masks as cached textures over Render Result."""
        clips = (
            frame.clip_textures.bind(lambda builders: accumulated(paired(builder(), Ok(color)) for builder, color, on in zip(builders, (self.under, self.over), (switches.low, switches.high)) if on))
            if switches.low or switches.high
            else Ok(())
        )
        contours = frame.contour_texture().map(lambda texture: ((texture, self.contour),)) if switches.contours else Ok(())
        return combined(lambda clip_rows, contour_rows: Some((*clip_rows, *contour_rows)).filter(bool), clips, contours)

    @staticmethod
    def loupe_read(identity: Identity, _metrics: Metrics) -> Outcome[Option[LoupeState]]:
        """Resolves cached full-resolution `viewer_image` / Render Result / captured frame texture for the cursor loupe."""

        def resolved(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor, held: Charted) -> Outcome[Option[LoupeState]]:
            match held.loupe:
                case False:
                    return Ok(NOTHING)
                case True:
                    zoom = LoupeZoom.__members__.get(held.loupe_zoom, LoupeZoom.X1)

                    def loaded(image: bpy.types.Image) -> Option[LoupeState]:
                        return image_texture(image).map(lambda texture: LoupeState(texture=texture, zoom=zoom, transfer=image_transfer(image)))

                    live = render_viewer_image(scene, space).bind(loaded).or_else_with(lambda: option.of_optional(scene.viewer_image).bind(loaded))
                    return live.map(lambda loupe: Ok(Some(loupe))).default_with(
                        lambda: (
                            option
                            .of_optional(shown_slot(scene, space))
                            .bind(lambda key: option.of_optional(FRAMES[identity].get(key)))
                            .map(lambda frame: frame.display_texture().map(lambda texture: Some(LoupeState(texture=texture, zoom=zoom, transfer=ColorTransfer.RAW))))
                            .default_value(Ok(NOTHING))
                        )
                    )

        match bpy.context.screen, bpy.context.scene, bpy.context.space_data:
            case bpy.types.Screen() as screen, bpy.types.Scene() as scene, bpy.types.SpaceImageEditor() as space:
                return FrameCharts.switches.read(identity, screen).bind(partial(resolved, scene, space))
            case _:
                return Ok(NOTHING)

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
        """Per-screen scope, stop-contour, and cursor loupe controls."""
        return Section(
            key=self.switches.key,
            rows=tuple(Property(target=Member(root=self.switches, path=(name,))) for name in ("histogram", "vectorscope", "chromaticity", "contours", "loupe", "loupe_zoom")),
            condition=Some(RESULT),
        )

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Returns render capture, off-draw `ScopeOverlay` charts, clipping/contour masks, `CursorOverlay` loupe, and Image keybindings."""
        refreshes = (SIGNAL[identity], *((self.switches, name) for name in annotated(Charted)))

        def invalidated() -> Outcome[None]:
            PreviewQueue.invalidate(identity, scene=bpy.context.scene)
            return SIGNAL[identity].fired()

        return self.switches.bound(identity).map(
            lambda attached: (
                ResultRead(capture=partial(self.captured, identity), codes=True),
                ScopeOverlay(kind=ScopeKind.STOP_HISTOGRAM, source=self.scope_sample, enabled=partial(self.switch_enabled, lambda held: held.histogram), shown=RESULT, corner=Align.START),
                ScopeOverlay(kind=ScopeKind.VECTORSCOPE, source=self.scope_sample, enabled=partial(self.switch_enabled, lambda held: held.vectorscope), shown=RESULT, corner=Align.END),
                ScopeOverlay(kind=ScopeKind.CHROMATICITY, source=self.scope_sample, enabled=partial(self.switch_enabled, lambda held: held.chromaticity), shown=RESULT, corner=Align.CENTER),
                overlaid(Masks(read=lambda _metrics: self.read(identity, lambda held: held.low or held.high or held.contours, self.tinted)), RESULT, refreshes),
                CursorOverlay[LoupeState](
                    drawing=Drawing(area=IMAGE_AREA, part=DrawingPart(read=partial(self.loupe_read, identity), drawn=LoupeState.drawn), refreshes=refreshes), space="IMAGE_EDITOR"
                ),
                *(Subscription(owner=attached.form, setting=attached.form.bl_rna.properties[name], body=invalidated) for name in ("histogram", "vectorscope", "chromaticity")),
                Subscription(owner=bpy.types.SpaceImageEditor, setting=bpy.types.SpaceImageEditor.bl_rna.properties["render_slot"], body=invalidated),
                Keymap(
                    keymap="Image",
                    bindings=tuple((chord, Placement.context(bpy.ops.wm.context_toggle, ("screen", attached.name, name))) for chord, name in ((Chord(type="O"), "high"), (Chord(type="U"), "low"))),
                ),
            )
        )


# --- [COMPOSITION] ----------------------------------------------------------------------

charts: Final = FrameCharts()
scopes: Final = charts.section
history: Final = HistoryBrowser(icon="SPLIT_VERTICAL", view=lambda identity, scene: combined(DisplayView.exposed, current_view(identity, scene, reader=effect_chain.view), gain(identity, scene)))
rows: Final = (
    charts,
    hold_original,
    cycle_loupe,
    toggle_chrome,
    Append(target=IMAGE_PT_view_histogram, rows=(charts.clips,)),
    Panel(section=scopes, at=Beside(IMAGE_PT_view_histogram)),
    history,
    RenderView(at=Beside(IMAGE_PT_render_slots)),
    Keymap(
        keymap="Image",
        bindings=(
            (Chord(type="Y"), Placement(history.compare.showing, {"mode": Mode.SIDE_BY_SIDE.name})),
            (Chord(type="Y", shift=1), Placement(history.compare.showing, {"mode": Mode.VERTICAL_WIPE.name})),
            (Chord(type="W"), Placement(history.compare.showing, {"mode": Mode.HORIZONTAL_WIPE.name})),
            (Chord(type="Y", alt=1), Placement(history.compare.showing, {"mode": Mode.OFF.name})),
            (Chord(type="W", alt=1), Placement(history.compare.mirroring)),
            (Chord(type="RET"), Placement(history.compare.swapping)),
            (Chord(type="D", shift=1), Placement.context(bpy.ops.wm.context_toggle, ("scene", "render", "use_compositing"))),
            (Chord(type="BACK_SLASH", value="PRESS"), Placement(hold_original)),
            (Chord(type="Z", alt=1, shift=1), Placement(cycle_loupe)),
            (Chord(type="SLASH"), Placement(toggle_chrome)),
        ),
    ),
    Append(target=IMAGE_HT_header, rows=history.compare.header),
    Panel(section=history.section(), at=Beside(IMAGE_PT_render_slots)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CapturedFrame", "Charted", "FrameCharts", "SlotKey", "clipping", "cycle_loupe", "history", "hold_original", "rows", "scopes", "shown_slot", "toggle_chrome"]
