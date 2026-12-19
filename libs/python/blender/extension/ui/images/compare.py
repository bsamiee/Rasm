"""Wide-gamut and HDR-aware before/after compare in the image editor."""

from collections.abc import Callable
from enum import auto, Enum
from functools import cache, cached_property, partial
from typing import Annotated, Final

import bpy
from expression import Error, Ok, Option, Some
from expression.collections import seq
import gpu
from gpu_extras.batch import batch_for_shader
from mathutils import Matrix
import msgspec

from rasm.records.faults import combined, Outcome

from ...commands.operators import Answer, Call, Done, Empty, Operator
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration
from ...data.rna.conditions import Condition
from ...data.rna.descriptors import Value, written
from ...data.rna.enums import enum_choices
from ...data.rna.paths import RnaPath, root_in, rooted
from ...settings.attachments import Attached, Attachment
from ..drawing.canvas import Align, Canvas, ColorTransfer, configured, DECODED, draw_batch, FontStyle, programs, QUAD, Rect, Shadow, UNCLIPPED
from ..drawing.handlers import Refresh
from ..elements.gizmos import GizmoGroup, point_handle, TargetHandler
from ..layout.members import Member
from ..layout.rows import Layout, native_row, Property
from ..resources.icons import Icon
from ..resources.previews import Texture
from ..resources.theme import Color, display_color, hdr_active, Metrics
from .views import framed, HANDLE, image_type, overlaid, RENDER_VIEWER

# --- [TYPES] ----------------------------------------------------------------------------


class Mode(Enum):
    """Before frame layout: hidden, wiped along either axis, or set beside the shown frame."""

    OFF = auto()
    VERTICAL_WIPE = auto()
    HORIZONTAL_WIPE = auto()
    SIDE_BY_SIDE = auto()


type Wipe = tuple[Compare, Rect, tuple[float, float]]

# --- [CONSTANTS] ------------------------------------------------------------------------

MODES: Final = enum_choices(Mode)

# --- [MODELS] ---------------------------------------------------------------------------


class Compare(bpy.types.PropertyGroup):
    """Screen compare: the before frame's layout, split, and side."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Compare", description="Before frame layout over the shown image", items=MODES)]
    split: Annotated[float, bpy.props.FloatProperty(name="Split", description="Wipe position across the frame", subtype="FACTOR", min=0.0, max=1.0, default=0.5)]
    swapped: Annotated[bool, bpy.props.BoolProperty(name="Swap", description="Draw the before frame right of or below the split")]


class Showing(bpy.types.PropertyGroup):
    """Layout a show command toggles."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Compare", description="Layout to show, hiding the before frame while it shows in this layout", items=MODES)]


def _composition(
    compare: Compare, frame: Rect, bounds: Rect, size: tuple[float, float], names: tuple[str, str], metrics: Metrics, text: float, /
) -> tuple[Rect, Rect, Rect | None, tuple[tuple[str, float, float, Align], ...]]:
    """Places the before image and its captions relative to the visible frame."""
    width, height = size
    visible = frame.intersection(bounds)
    gap, inset = metrics.line(1.0), metrics.margin
    center_x, center_y = frame.center
    plate = frame.located(center_x - width / 2, center_y - height / 2, width, height)
    line = visible.top - inset - text
    mode = Mode[compare.mode]
    match mode:
        case Mode.OFF:
            return plate, bounds, None, ()
        case Mode.SIDE_BY_SIDE:
            beside = plate.located(frame.right + gap if compare.swapped else frame.x - gap - width, plate.y, width, height)
            outer, inner = ((beside.x + inset, Align.START), (frame.right - inset, Align.END)) if compare.swapped else ((beside.right - inset, Align.END), (frame.x + inset, Align.START))
            return beside, beside, None, ((names[0], outer[0], line, outer[1]), (names[1], inner[0], line, inner[1]))
        case _:
            first, last = reversed(names) if compare.swapped else names
            across = mode is Mode.VERTICAL_WIPE
            fraction = compare.split if across else 1.0 - compare.split
            origin, extent = (frame.x, frame.width) if across else (frame.y, frame.height)
            start, end = (bounds.x, bounds.right) if across else (bounds.y, bounds.top)
            at = origin + fraction * extent
            cut = max(start, min(at, end))
            low, high = (cut, end) if compare.swapped == across else (start, cut)
            if across:
                clip = bounds.located(low, bounds.y, high - low, bounds.height)
                rule = bounds.located(at, visible.y, 0.0, visible.height) if start <= at < end and visible.height > 0.0 else None
                captions = ((first, at - inset, line, Align.END), (last, at + inset, line, Align.START))
            else:
                clip = bounds.located(bounds.x, low, bounds.width, high - low)
                rule = bounds.located(visible.x, at, visible.width, 0.0) if start <= at < end and visible.width > 0.0 else None
                captions = ((first, visible.x + inset, at + inset, Align.START), (last, visible.x + inset, at - inset - text, Align.START))
            return plate, clip, rule, captions if rule is not None else ()


def _draw_compare(compare: Callable[[bpy.types.Context], Option[Compare]], state: Texture[tuple[str, str]], canvas: Canvas, /) -> None:
    """Draws the before frame in the editor's display channels with its split rule and captions."""
    (texture, names), metrics = state, canvas.metrics
    style = metrics.styles.widget
    tint = display_color(metrics.preferences.themes[0].image_editor.metadatatext)
    strokes = (*((shadow.color, shadow.offset) for shadow in Shadow.of(metrics).to_list()), (tint, (0.0, 0.0)))

    def pictured(plate: Rect, channels: str, *, preserve_hdr: bool) -> None:
        match channels:
            case "COLOR":
                Canvas.picture(texture, plate, blend="NONE", transfer=ColorTransfer.RAW)
            case "COLOR_ALPHA":
                Canvas.checkered(plate, metrics.checker())
                Canvas.picture(texture, plate, blend="ALPHA_PREMULT", transfer=ColorTransfer.RAW)
            case channel if (shown := {"RED": 0, "GREEN": 1, "BLUE": 2, "ALPHA": 3}.get(channel)) is not None:
                shader, quad = channeled_program()
                with Canvas.mapped(plate):
                    draw_batch(
                        quad,
                        configured(
                            (shader, UNCLIPPED),
                            partial(shader.uniform_sampler, "image", texture),
                            partial(shader.uniform_int, "shown", shown),
                            partial(shader.uniform_bool, "preserveHdr", preserve_hdr),
                        ),
                    )
            case _:
                pass

    def ruled(rule: Rect) -> None:
        lines = canvas.lines(1.0)

        def stroked(entry: tuple[Color, tuple[float, float]]) -> None:
            shade, (dx, dy) = entry
            with Canvas.mapped(rule.translated(dx, dy)):
                draw_batch(diagonal_batch(), configured(lines, partial(lines[0].uniform_float, "color", shade)))

        seq.iter(stroked)(strokes)

    match canvas.space, compare(bpy.context):
        case bpy.types.SpaceImageEditor(display_channels=channels, zoom=zoom, render_scene=render_scene), Some(held):
            across, up = float(zoom[0]), float(zoom[1])
            plate, clip, rule, captions = _composition(held, framed(canvas.region), canvas.extent, (texture.width * across, texture.height * up), names, metrics, metrics.font(style))
            texture.filter_mode(min(across, up) < 1.0)
            hdr = hdr_active(bpy.context.window, render_scene or bpy.context.scene)
            canvas.clipped(clip, partial(pictured, plate, channels, preserve_hdr=hdr))
            seq.iter(ruled)(() if rule is None else (rule,))
            for label, x, y, align in captions:
                canvas.label(label, (x, y), tint, FontStyle(size=style, align=align))
        case _:
            return


# --- [SERVICES] -------------------------------------------------------------------------


class CompareView(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Before frame over images of `kinds` under each screen's compare, with its split handle, header toggles, and commands."""

    # --- [STATE]

    key: Key
    icon: Icon
    read: Callable[[Identity, Metrics], Outcome[Option[Texture[tuple[str, str]]]]]
    kinds: tuple[str, ...] = ("RENDER_RESULT",)
    refreshes: Callable[[Identity], tuple[Refresh, ...] | Outcome[tuple[Refresh, ...]]] = lambda _identity: ()

    @cached_property
    def state(self) -> Attachment[Compare]:
        """Screen compare."""
        return Attachment(key=self.key, form=Compare, owner=bpy.types.Screen)

    @property
    def shown(self) -> Condition:
        """Condition that the editor shows an image of `kinds` or acts as a Blender 5.4 Render Viewer when render results are accepted."""
        matching = image_type(self.kinds)
        return (RENDER_VIEWER | matching) if "RENDER_RESULT" in self.kinds else matching

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Screen compare the handle, overlay, and header bind."""
        return (self.state,)

    # --- [COMMANDS]

    def screened[T: bpy.types.PropertyGroup](self, call: Call[T], path: RnaPath, value: Callable[[Compare], Value]) -> Outcome[Answer]:
        """Writes one change of the calling screen's compare."""
        return rooted(bpy.types.Screen, call.context).bind(lambda screen: self.state.read(call.identity, screen)).bind(lambda held: written(held, path, value(held))).map(lambda _: Done())

    def show_compare(self, call: Call[Showing]) -> Outcome[Answer]:
        """Show the before frame in a layout, hiding it while it shows in that layout."""
        wanted = call.properties.mode
        return self.screened(call, ("mode",), lambda held: Mode.OFF.name if held.mode == wanted else wanted)

    def mirror_split(self, call: Call[Empty]) -> Outcome[Answer]:
        """Mirror the wipe across the frame."""
        return self.screened(call, ("split",), lambda held: 1.0 - held.split)

    def swap_sides(self, call: Call[Empty]) -> Outcome[Answer]:
        """Draw the before frame on the other side of the split."""
        return self.screened(call, ("swapped",), lambda held: not held.swapped)

    @cached_property
    def showing(self) -> Operator[Showing]:
        """Command toggling a layout, keyed `show_<key>`."""
        return Operator.of(Showing, condition=Some(self.shown), options=frozenset(), named=Some(f"show_{self.key}"))(self.show_compare)

    @cached_property
    def mirroring(self) -> Operator[Empty]:
        """Command mirroring the split, keyed `mirror_<key>`."""
        return Operator.of(Empty, condition=Some(self.shown), options=frozenset(), icon=Some("MOD_MIRROR"), named=Some(f"mirror_{self.key}"))(self.mirror_split)

    @cached_property
    def swapping(self) -> Operator[Empty]:
        """Command swapping the sides, keyed `swap_<key>`."""
        return Operator.of(Empty, condition=Some(self.shown), options=frozenset(), icon=Some("ARROW_LEFTRIGHT"), named=Some(f"swap_{self.key}"))(self.swap_sides)

    # --- [HANDLES]

    @staticmethod
    def compared(attached: Attached[Compare], context: bpy.types.Context) -> Option[Compare]:
        """Returns the context screen's compare while it shows the before frame."""
        return root_in(bpy.types.Screen, context).map(attached.struct).filter(lambda held: Mode[held.mode] is not Mode.OFF)

    def wiped(self, attached: Attached[Compare], context: bpy.types.Context) -> Option[Wipe]:
        """Returns a shown wipe with the frame and visible frame middle from the frame origin."""

        def measured(held: Compare, region: bpy.types.Region, frame: Rect) -> tuple[Compare, Rect, tuple[float, float]]:
            return held, frame, ((max(frame.x, 0.0) + min(frame.x + frame.width, region.width)) / 2 - frame.x, (max(frame.y, 0.0) + min(frame.y + frame.height, region.height)) / 2 - frame.y)

        return (
            self
            .compared(attached, context)
            .filter(lambda held: Mode[held.mode] is not Mode.SIDE_BY_SIDE)
            .bind(
                lambda held: root_in(bpy.types.Region, context).bind(
                    lambda region: Some(framed(region)).filter(lambda frame: frame.width > 0.0 and frame.height > 0.0).map(partial(measured, held, region))
                )
            )
        )

    @staticmethod
    def handle(state: Wipe) -> Outcome[Option[Matrix]]:
        """Places the split handle at the frame origin."""
        _, frame, _ = state
        return Ok(Some(Matrix.Translation((frame.x, frame.y, 0.0))))

    @staticmethod
    def offset(state: Wipe) -> tuple[float, ...]:
        """Returns the split offset at the visible frame middle."""
        held, frame, middle = state
        return (held.split * frame.width, middle[1], 0.0) if Mode[held.mode] is Mode.VERTICAL_WIPE else (middle[0], (1.0 - held.split) * frame.height, 0.0)

    def moved(self, attached: Attached[Compare], context: bpy.types.Context, values: tuple[float, ...]) -> Outcome[None]:
        """Writes the split the handle's offset along the wipe axis gives."""

        def split(held: Compare, frame: Rect, _middle: tuple[float, float]) -> Outcome[None]:
            return written(held, ("split",), values[0] / frame.width if Mode[held.mode] is Mode.VERTICAL_WIPE else 1.0 - values[1] / frame.height).map(lambda _: None)

        return self.wiped(attached, context).starmap(split).default_value(Ok(None))

    # --- [SECTIONS]

    @property
    def header(self) -> tuple[Layout]:
        """Layout and swap toggles, drawn while the editor shows an image of `kinds`."""
        return (
            Layout(
                rows=(
                    Property(target=Member(root=self.state, path=("mode",)), icon=Some(self.icon)),
                    native_row(lambda layout: layout.separator(type="SPACE")),
                    Property(target=Member(root=self.state, path=("swapped",)), keywords={"icon_only": True}, icon=Some("ARROW_LEFTRIGHT")),
                ),
                visible=Some(self.shown),
            ),
        )

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Returns the compare, its commands, the split handle, the before frame overlay, and its shader release."""

        def rows(attached: Attached[Compare], refreshes: tuple[Refresh, ...]) -> Acquisitions:
            bind = TargetHandler[Wipe].vector(read=self.offset, write=partial(self.moved, attached))
            handle = point_handle(bind, size=HANDLE, space=Some(self.handle))
            return (
                self.showing,
                self.mirroring,
                self.swapping,
                GizmoGroup(key=self.key, space="IMAGE_EDITOR", gizmos=(handle,), read=lambda context: Ok(self.wiped(attached, context)), condition=Some(self.shown)),
                overlaid(partial(self.read, identity), partial(_draw_compare, partial(self.compared, attached)), self.shown, refreshes),
                COMPARE_PROGRAMS,
            )

        refreshes = self.refreshes(identity)
        return combined(rows, self.state.bound(identity), refreshes if isinstance(refreshes, Ok | Error) else Ok(refreshes))


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def channeled_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Builds the HDR/wide-gamut-aware single-channel grayscale shader and unit quad."""
    interface = gpu.types.GPUStageInterfaceInfo("surface_compare_channels")
    interface.smooth("VEC2", "uv")
    info = gpu.types.GPUShaderCreateInfo()
    info.vertex_in(0, "VEC2", "pos")
    info.vertex_out(interface)
    info.sampler(0, "FLOAT_2D", "image")
    info.push_constant("MAT4", "ModelViewProjectionMatrix")
    info.push_constant("INT", "shown")
    info.push_constant("BOOL", "srgbTarget")
    info.push_constant("BOOL", "preserveHdr")
    info.fragment_out(0, "VEC4", "fragColor")
    info.vertex_source("void main() { uv = pos; gl_Position = ModelViewProjectionMatrix * vec4(pos, 0.0, 1.0); }")
    info.fragment_source(
        DECODED
        + """
void main() {
    float val = texture(image, uv)[shown];
    vec3 gray = preserveHdr ? vec3(val) : targeted(vec3(val));
    fragColor = vec4(gray, 1.0);
}
"""
    )
    shader = gpu.shader.create_from_info(info)
    return shader, batch_for_shader(shader, "TRI_STRIP", {"pos": QUAD})


@cache
def diagonal_batch() -> gpu.types.GPUBatch:
    """Batches the unit diagonal a rule rectangle maps onto its line."""
    return batch_for_shader(gpu.shader.from_builtin("POLYLINE_UNIFORM_COLOR"), "LINES", {"pos": (QUAD[0], QUAD[-1])})


# --- [COMPOSITION] ----------------------------------------------------------------------

COMPARE_PROGRAMS: Final = programs(channeled_program.cache_clear, diagonal_batch.cache_clear)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Compare", "CompareView", "Mode", "Showing"]
