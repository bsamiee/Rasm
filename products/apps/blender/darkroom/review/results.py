"""Darkroom render review: cached off-draw scopes (StopHistogram, Vectorscope, Chromaticity), clipping tints, whole-stop luminance contours, hold-Original modal preview, cursor Loupe shader, Image Editor chrome toggle, and render history compare."""

from collections.abc import Callable, Mapping
from contextlib import nullcontext
from enum import Enum
from functools import cache, cached_property, partial
import math
from operator import delitem
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, TYPE_CHECKING

from bl_ui.space_image import IMAGE_HT_header, IMAGE_PT_render_slots, IMAGE_PT_view_histogram
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
import gpu
from gpu_extras.batch import batch_for_shader
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.commands.keymaps import Chord, Keymap
from rasm.blender.commands.modal import Modal, Travel
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator, Placement
from rasm.blender.data.ids.ids import Handle
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import Acquisitions, Declaration, Resource, Subscription
from rasm.blender.data.rna.conditions import Setting
from rasm.blender.data.rna.descriptors import Descriptor, Value, written
from rasm.blender.data.rna.paths import RnaPath, root_in, rooted
from rasm.blender.data.rna.properties import annotated, enum_choices
from rasm.blender.data.rna.snapshots import assigned, Snapshot
from rasm.blender.render.color.buffers import viewing_processor
from rasm.blender.render.color.spaces import current_view, file_colorspace, NO_LOOK
from rasm.blender.render.outputs.results import CompletedRender, Consume, ResultRead
from rasm.blender.render.previews.queue import PreviewQueue
from rasm.blender.render.previews.runtime import viewer_texture
from rasm.blender.render.review.scopes import ScopeKind, ScopeOverlay, ScopeSample
from rasm.blender.render.review.viewer import HistoryBrowser
from rasm.blender.settings.attachments import Attachment
from rasm.blender.ui.drawing.canvas import Align, Canvas, ColorTransfer, configured, DECODED, draw_batch, FontStyle, image_transfer, programs, QUAD, Rect, UNCLIPPED
from rasm.blender.ui.drawing.handlers import CursorOverlay, Drawing, DrawingPart, Signal
from rasm.blender.ui.elements.menus import Append
from rasm.blender.ui.elements.panels import Beside, Panel
from rasm.blender.ui.images.compare import Mode
from rasm.blender.ui.images.views import active_render_image, coverage, image_editor, Masks, overlaid, RenderView, RESULT
from rasm.blender.ui.layout.members import Member
from rasm.blender.ui.layout.rows import even, Layout, Property, Separator
from rasm.blender.ui.layout.sections import Section
from rasm.blender.ui.resources.icons import Icon
from rasm.blender.ui.resources.previews import Texture, uploaded
from rasm.blender.ui.resources.theme import Color, Metrics
from rasm.blender.ui.screens.areas import AreaQuery, AreaRef, Located, reached
from rasm.imaging.analysis.metering import ClippedCounts, Clipping, Samples
from rasm.imaging.color.processors import converted_image, DisplayView, GRAY, WorkingSpace
from rasm.imaging.files.buffers import applied, rgba
from rasm.imaging.files.images import ImageFile
from rasm.records import accumulated, combined, Fault, Outcome, paired, Reason

from ..catalog import effect_chain
from ..effects.grade.exposure import gain

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type SlotKey = tuple[str, str]
type ChromeFlags = tuple[bool, bool, bool, bool]


class LoupeZoom(Enum):
    """Cursor loupe magnification factors cycling 1:1, 2:1, and 4:1."""

    X1 = (1.0, "1:1")
    X2 = (2.0, "2:1")
    X4 = (4.0, "4:1")

    def __init__(self, factor: float, caption: str) -> None:
        """Stores magnification factor and display badge."""
        self.factor = factor
        self.caption = caption


# --- [CONSTANTS] ------------------------------------------------------------------------

IMAGE_SPACE: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("IMAGE_EDITOR",))
IMAGE_AREA: Final = AreaQuery(space=bpy.types.SpaceImageEditor, ui_type=Some("IMAGE_EDITOR"))
CHROME_MEMBERS: Final[tuple[str, str, str, str]] = ("show_region_header", "show_region_toolbar", "show_region_ui", "show_region_tool_header")
CHROME_DEFAULT: Final[ChromeFlags] = (True, False, True, False)
ORIGINAL_VIEW_DESCRIPTORS: Final = tuple(
    Descriptor.of(bpy.types.Scene, ("view_settings", member), bpy.types.Property) for member in ("look", "exposure", "gamma", "use_white_balance", "use_curve_mapping")
)
NEUTRAL_VIEW_VALUES: Final[Mapping[RnaPath, Value]] = MappingProxyType({
    ("view_settings", "look"): NO_LOOK,
    ("view_settings", "exposure"): 0.0,
    ("view_settings", "gamma"): 1.0,
    ("view_settings", "use_white_balance"): False,
    ("view_settings", "use_curve_mapping"): False,
})
LOUPE_RING_COLOR: Final[Color] = (1.0, 1.0, 1.0, 0.85)
LOUPE_UNITS: Final = 8
LOUPE_ZOOM_ITEMS: Final = enum_choices(LoupeZoom)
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
    loupe_zoom: Annotated[str, bpy.props.EnumProperty(name="Loupe Zoom", description="Pixel magnification inside the cursor loupe", items=LOUPE_ZOOM_ITEMS)]


class CapturedFrame(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Last render's captured frame keyed by `(image.name_full, render_slot)`, with off-draw linear buffers, clipping masks, and stop-contour mask."""

    scene: Handle[bpy.types.Scene]
    slot: SlotKey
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
            return cache(lambda: coverage(mask))

        return self.clip_masks.map(lambda held: held.map(lambda pair: (uploaded_mask(pair[0]), uploaded_mask(pair[1]))).default_value(()))

    @cached_property
    def contour_texture(self) -> Callable[[], Outcome[gpu.types.GPUTexture]]:
        """Uploads the precomputed whole-stop contour mask once on first draw."""
        return cache(lambda: self.contour_mask.bind(coverage))

    @cached_property
    def display_texture(self) -> Callable[[], Outcome[gpu.types.GPUTexture]]:
        """Uploads display-formed RGBA16F texture once when the cursor loupe falls back to the captured frame."""
        return cache(lambda: viewing_processor(PyOpenColorIO.GetCurrentConfig(), self.view, working=self.working).map(lambda cpu: applied(cpu, rgba(self.linear))).bind(uploaded))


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


class LoupeState(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Cached full-resolution texture and magnification read by the `CursorOverlay` loupe shader."""

    texture: gpu.types.GPUTexture
    zoom: LoupeZoom
    linear_to_srgb: bool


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
    match active_render_image(scene, space).to_optional():
        case bpy.types.Image(type="RENDER_RESULT") as result if result == scene.render_image:
            active_name = option.of_optional(result.render_slots.active).map(lambda slot: slot.name).default_value("")
            return (result.name_full, space.render_slot or active_name)
        case _:
            return None


def captured_slot(scene: bpy.types.Scene, completed: CompletedRender) -> Option[SlotKey]:
    """Resolves `(image.name_full, slot_name)` for a completed render."""

    def slot_name(result: bpy.types.Image) -> Option[str]:
        match completed.slot_name, completed.slot:
            case str() as name, _:
                return Some(name)
            case None, int() as index if 0 <= index < len(result.render_slots):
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


def stop_contour_mask(config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[NDArray[numpy.float32]]:
    """Computes an off-draw `(H, W)` float32 mask of whole-stop `floor(log2(Y / 0.18))` transitions over covered pixels."""

    def contoured(samples: Samples) -> NDArray[numpy.float32]:
        finite = samples.finite
        stops = numpy.floor(numpy.log2(numpy.maximum(samples.luminance, Samples.floor) / GRAY)).astype(numpy.int32)
        padded_finite = numpy.pad(finite, 1, mode="constant", constant_values=False)
        padded_stops = numpy.pad(stops, 1, mode="edge")
        boundary = (padded_finite[1:-1, 2:] & (stops != padded_stops[1:-1, 2:])) | (padded_finite[2:, 1:-1] & (stops != padded_stops[2:, 1:-1]))
        return (finite & boundary).astype(numpy.float32)

    return Samples.of(config, plane, working=working).map(contoured)


def clipped_summary(identity: Identity, context: bpy.types.Context) -> str:
    """Returns the cached union high-clipped percentage badge for the shown render slot without touching pixels."""
    match context.scene:
        case bpy.types.Scene() as scene:
            return (
                active_slot_key(scene)
                .bind(lambda key: option.of_optional(FRAMES[identity].get(key)))
                .filter(lambda frame: frame.scene == Handle.of(scene))
                .bind(lambda frame: frame.clipped.to_option())
                .map(lambda counts: f"{counts.high_percent:.1f}% clipped" if counts.high_union_count > 0 else "0% clipped")
                .default_value("")
            )
        case _:
            return ""


def clipping_masks(codes: NDArray[numpy.uint8 | numpy.uint16]) -> tuple[NDArray[numpy.float32], NDArray[numpy.float32]]:
    """Computes off-draw low and high union clipping masks from written integer codes."""
    clip = Clipping.of(codes)
    return (numpy.any(clip.low_channels, axis=-1).astype(numpy.float32), numpy.any(clip.high_channels, axis=-1).astype(numpy.float32))


def image_gpu_texture(image: bpy.types.Image) -> Option[gpu.types.GPUTexture]:
    """Reads Blender's cached `GPUTexture` for a live `bpy.types.Image` without allocating per draw."""
    if bpy.app.background or not image.has_data:
        return NOTHING
    try:
        texture = gpu.texture.from_image(image)
    except (AttributeError, RuntimeError, ValueError):
        return NOTHING
    return Some(texture).filter(lambda held: held.width > 0 and held.height > 0)


@cache
def loupe_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Compiles the circular pixel-loupe `POST_PIXEL` shader and unit quad once per extension session."""
    vertex = "void main() { local = pos; gl_Position = ModelViewProjectionMatrix * vec4(pos, 0.0, 1.0); }"
    fragment = (
        DECODED
        + """
vec3 linear_to_srgb(vec3 c) {
    vec3 clamped = max(c, vec3(0.0));
    return mix(clamped * 12.92, 1.055 * pow(clamped, vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), clamped));
}

void main() {
    float diameter = params.x;
    float border_width = params.y;
    bool encode_srgb = params.z > 0.5;
    vec2 delta = local - vec2(0.5);
    float dist = length(delta) * diameter;
    float radius = 0.5 * diameter;
    float px = max(fwidth(dist), 1e-6);
    float inside = clamp(0.5 + (radius - dist) / px, 0.0, 1.0);
    if (inside <= 0.0) {
        discard;
    }
    vec2 uv = uvBox.xy + delta * uvBox.zw;
    ivec2 tex_size = textureSize(image, 0);
    bool in_bounds = uv.x >= 0.0 && uv.x < 1.0 && uv.y >= 0.0 && uv.y < 1.0 && tex_size.x > 0 && tex_size.y > 0;
    vec3 fill_rgb = vec3(0.08);
    if (in_bounds) {
        ivec2 coord = clamp(ivec2(floor(uv * vec2(tex_size))), ivec2(0), tex_size - ivec2(1));
        vec4 sample_rgba = texelFetch(image, coord, 0);
        fill_rgb = encode_srgb ? linear_to_srgb(sample_rgba.rgb) : sample_rgba.rgb;
    }
    vec2 px_offset = abs(delta * diameter);
    bool cross = ((px_offset.x <= 0.75 && px_offset.y >= 3.0 && px_offset.y <= 9.0) || (px_offset.y <= 0.75 && px_offset.x >= 3.0 && px_offset.x <= 9.0));
    vec3 interior = cross ? mix(fill_rgb, targeted(borderColor.rgb), 0.65) : fill_rgb;
    float rim = clamp(0.5 + (dist - (radius - border_width)) / px, 0.0, 1.0) * borderColor.a;
    vec3 rgb = mix(interior, targeted(borderColor.rgb), rim);
    fragColor = vec4(rgb * inside, inside);
}
"""
    )
    interface = gpu.types.GPUStageInterfaceInfo("pixel_loupe")
    interface.smooth("VEC2", "local")
    info = gpu.types.GPUShaderCreateInfo()
    info.sampler(0, "FLOAT_2D", "image")
    info.vertex_in(0, "VEC2", "pos")
    info.vertex_out(interface)
    info.push_constant("MAT4", "ModelViewProjectionMatrix")
    info.push_constant("VEC4", "uvBox")
    info.push_constant("VEC4", "params")
    info.push_constant("VEC4", "borderColor")
    info.push_constant("BOOL", "srgbTarget")
    info.fragment_out(0, "VEC4", "fragColor")
    info.vertex_source(vertex)
    info.fragment_source(fragment)
    shader = gpu.shader.create_from_info(info)
    return shader, batch_for_shader(shader, "TRI_STRIP", {"pos": QUAD})


LOUPE_PROGRAMS: Final = programs(loupe_program.cache_clear)


def begin_original(context: bpy.types.Context, _travel: Travel) -> Outcome[OriginalRestore]:
    """Switches a 5.4 Render Viewer to `'LAYERS'`, or neutralizes scene view settings as a guarded fallback for static images."""

    def entered(at: Located, space: bpy.types.SpaceImageEditor) -> Outcome[OriginalRestore]:
        if (space.is_render_viewer or space.has_render_stages) and not space.is_property_readonly("render_stage"):
            prior: rna_enums.SpaceImageRenderStageItems = space.render_stage
            return written(space, ("render_stage",), "LAYERS").map(lambda _: (at.area.tag_redraw(), StageRestore(area=at.ref, prior=prior))[1])
        match space.image:
            case None:
                return Error(Fault.of(Reason.ABSENT, space, member="image"))
            case _:
                return rooted(bpy.types.Scene, context).bind(
                    lambda scene: Snapshot.capture(scene, Some(ORIGINAL_VIEW_DESCRIPTORS), inactive=True).bind(
                        lambda prior: assigned(scene, NEUTRAL_VIEW_VALUES).map(lambda _: (at.area.tag_redraw(), ViewRestore(area=at.ref, scene=Handle.of(scene), prior=prior))[1])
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
                current: ChromeFlags = (bool(space.show_region_header), bool(space.show_region_toolbar), bool(space.show_region_ui), bool(space.show_region_tool_header))
                if any(current):
                    saved[ref] = current
                    desired: ChromeFlags = (False, False, False, False)
                else:
                    prior = saved.pop(ref, CHROME_DEFAULT)
                    desired = prior if any(prior) else CHROME_DEFAULT
                return assigned(space, {(member,): flag for member, flag in zip(CHROME_MEMBERS, desired, strict=True)}).map(lambda _: (at.area.tag_redraw(), Done())[1])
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
    prerequisites: ClassVar[tuple[Declaration, ...]] = (switches, FRAMES, SIGNAL, CHROME_STATE, LOUPE_PROGRAMS, PreviewQueue())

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
                        clipped = Samples.of(config, linear_file.pixels, working=working).map(lambda samples: ClippedCounts.of(samples.color[samples.finite], 0.0, 1.0))
                        contours = stop_contour_mask(config, linear_file.pixels, working=working)
                        frames[slot_key] = CapturedFrame(
                            scene=handle, slot=slot_key, source=file, working=working, linear=linear_file.pixels, ungraded=ungraded, view=view, clip_masks=clips, clipped=clipped, contour_mask=contours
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
            if not held.loupe:
                return Ok(NOTHING)
            zoom = LoupeZoom[held.loupe_zoom] if held.loupe_zoom in LoupeZoom.__members__ else LoupeZoom.X1
            live = active_render_image(scene, space).bind(
                lambda img: image_gpu_texture(img).map(lambda tex: LoupeState(texture=tex, zoom=zoom, linear_to_srgb=image_transfer(img) is ColorTransfer.LINEAR_TO_SRGB))
            )
            if live.is_some():
                return Ok(live)
            viewer = viewer_texture(scene).map(lambda tex: LoupeState(texture=tex, zoom=zoom, linear_to_srgb=bpy.data.colorspace.working_space == "Linear Rec.709"))
            if viewer.is_some():
                return Ok(viewer)
            return (
                option
                .of_optional(shown_slot(scene, space))
                .bind(lambda key: option.of_optional(FRAMES[identity].get(key)))
                .map(lambda frame: frame.display_texture().map(lambda tex: Some(LoupeState(texture=tex, zoom=zoom, linear_to_srgb=False))))
                .default_value(Ok(NOTHING))
            )

        match bpy.context.screen, bpy.context.scene, bpy.context.space_data:
            case bpy.types.Screen() as screen, bpy.types.Scene() as scene, bpy.types.SpaceImageEditor() as space:
                return FrameCharts.switches.read(identity, screen).bind(partial(resolved, scene, space))
            case _:
                return Ok(NOTHING)

    @staticmethod
    def loupe_drawn(state: LoupeState, canvas: Canvas) -> None:
        """Draws the circular `POST_PIXEL` loupe at the cursor sampling the cached full-resolution texture."""
        match canvas.pointer:
            case Some((wx, wy)) if canvas.extent.contains(wx, wy):
                rx, ry = float(wx - canvas.region.x), float(wy - canvas.region.y)
                raw_u, raw_v = canvas.region.view2d.region_to_view(rx, ry)
                u, v = float(raw_u), float(raw_v)
                if not (math.isfinite(u) and math.isfinite(v) and 0.0 <= u <= 1.0 and 0.0 <= v <= 1.0):
                    return
                diameter = min(float(canvas.metrics.unit * LOUPE_UNITS), 0.75 * min(canvas.extent.width, canvas.extent.height))
                if diameter <= 4.0:
                    return
                uv_span = (diameter / (state.zoom.factor * state.texture.width), diameter / (state.zoom.factor * state.texture.height))
                border = float(canvas.metrics.line(1.5))
                rect = Rect(x=wx - 0.5 * diameter, y=wy - 0.5 * diameter, width=diameter, height=diameter)
                shader, quad = loupe_program()
                with Canvas.mapped(rect), Canvas.blended("ALPHA_PREMULT"):
                    draw_batch(
                        quad,
                        configured(
                            (shader, UNCLIPPED),
                            partial(shader.uniform_sampler, "image", state.texture),
                            partial(shader.uniform_float, "uvBox", (u, v, uv_span[0], uv_span[1])),
                            partial(shader.uniform_float, "params", (diameter, border, 1.0 if state.linear_to_srgb else 0.0, 0.0)),
                            partial(shader.uniform_float, "borderColor", LOUPE_RING_COLOR),
                        ),
                    )
                label_size = float(canvas.metrics.scaled(9.0))
                canvas.label(state.zoom.caption, (wx, rect.y - label_size - float(canvas.metrics.scaled(3.0))), LOUPE_RING_COLOR, FontStyle(size=label_size, align=Align.CENTER))
            case _:
                return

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
                    drawing=Drawing(area=IMAGE_AREA, part=DrawingPart(read=partial(self.loupe_read, identity), drawn=self.loupe_drawn), refreshes=refreshes), space="IMAGE_EDITOR"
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

__all__ = [
    "CapturedFrame",
    "Charted",
    "FrameCharts",
    "LoupeState",
    "LoupeZoom",
    "SlotKey",
    "clipped_summary",
    "cycle_loupe",
    "history",
    "hold_original",
    "rows",
    "scopes",
    "shown_slot",
    "stop_contour_mask",
    "toggle_chrome",
]
