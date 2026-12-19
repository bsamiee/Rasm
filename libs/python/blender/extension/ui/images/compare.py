"""Wide-gamut and HDR-aware before/after compare in the image editor."""

from collections.abc import Callable
from enum import auto, Enum
from functools import cache, cached_property, partial
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, Some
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
from ..drawing.canvas import Align, Canvas, configured, DECODED, draw_batch, FontStyle, programs, QUAD, Rect, Shadow, UNCLIPPED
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


class _Wipe(msgspec.Struct, frozen=True):
    """A directed split shared by overlay geometry and native handle movement."""

    owner: Compare
    frame: Rect
    visible: Rect
    axis: int

    @property
    def limits(self) -> tuple[float, float]:
        """Device coordinates at split zero and one."""
        return ((self.frame.x, self.frame.right), (self.frame.top, self.frame.y))[self.axis]

    @property
    def position(self) -> float:
        """Split coordinate along the moving axis."""
        start, end = self.limits
        return start + self.owner.split * (end - start)

    def offset(self) -> tuple[float, ...]:
        """Places the grip on the rule at the middle of the visible frame."""
        x, y = self.visible.center
        return (self.position - self.frame.x, y - self.frame.y, 0.0) if self.axis == 0 else (x - self.frame.x, self.position - self.frame.y, 0.0)

    def moved(self, values: tuple[float, ...], /) -> Outcome[None]:
        """Writes the split from a native grip offset."""
        start, end = self.limits
        origin = (self.frame.x, self.frame.y)[self.axis]
        return written(self.owner, ("split",), (values[self.axis] + origin - start) / (end - start)).map(lambda _: None)

    def section(self, bounds: Rect, start: float, end: float, /) -> Rect:
        """Replaces the bounds along the wipe axis with a clip interval or its rule."""
        return bounds.located(start, bounds.y, end - start, bounds.height) if self.axis == 0 else bounds.located(bounds.x, start, bounds.width, end - start)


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
    mode, swapped = Mode[compare.mode], compare.swapped
    if mode is Mode.SIDE_BY_SIDE:
        beside = plate.located(frame.right + gap if swapped else frame.x - gap - width, plate.y, width, height)
        before, after = ((beside.x + inset, Align.START), (frame.right - inset, Align.END)) if swapped else ((beside.right - inset, Align.END), (frame.x + inset, Align.START))
        return beside, beside, None, ((names[0], before[0], line, before[1]), (names[1], after[0], line, after[1]))

    axis = int(mode is Mode.HORIZONTAL_WIPE)
    wipe = _Wipe(compare, frame, visible, axis)
    at = wipe.position
    start, end = ((bounds.x, bounds.right), (bounds.y, bounds.top))[axis]
    cut = max(start, min(at, end))
    clip = wipe.section(bounds, *((cut, end) if swapped == (axis == 0) else (start, cut)))
    depth = (visible.height, visible.width)[axis]
    if not (start <= at < end and depth > 0.0):
        return plate, clip, None, ()
    first, last = reversed(names) if swapped else names
    captions = (
        ((first, at - inset, line, Align.END), (last, at + inset, line, Align.START))
        if axis == 0
        else ((first, visible.x + inset, at + inset, Align.START), (last, visible.x + inset, at - inset - text, Align.START))
    )
    return plate, clip, wipe.section(visible, at, at), captions


def _draw_compare(state: tuple[Compare, Texture[tuple[str, str]]], canvas: Canvas, /) -> None:
    """Draws the before frame in the editor's display channels with its split rule and captions."""
    held, (texture, names) = state
    metrics = canvas.metrics
    style = metrics.styles.widget
    tint = display_color(metrics.theme.image_editor.metadatatext)
    strokes = (*((shadow.color, shadow.offset) for shadow in Shadow.of(metrics).to_list()), (tint, (0.0, 0.0)))

    def pictured(plate: Rect, space: bpy.types.SpaceImageEditor) -> None:
        match space.display_channels:
            case "COLOR":
                Canvas.picture(texture, plate, blend="NONE")
            case "COLOR_ALPHA":
                canvas.checkered(plate)
                Canvas.picture(texture, plate, blend="ALPHA_PREMULT")
            case "RED" | "GREEN" | "BLUE" | "ALPHA" as channel:
                shader, quad = channeled_program()
                shown = ("RED", "GREEN", "BLUE", "ALPHA").index(channel)
                hdr = hdr_active(bpy.context.window, space.render_scene or bpy.context.scene)
                with Canvas.mapped(plate):
                    draw_batch(
                        quad,
                        configured(
                            (shader, UNCLIPPED), partial(shader.uniform_sampler, "image", texture), partial(shader.uniform_int, "shown", shown), partial(shader.uniform_bool, "preserveHdr", hdr)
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

    match canvas.space:
        case bpy.types.SpaceImageEditor(zoom=zoom) as space:
            across, up = float(zoom[0]), float(zoom[1])
            plate, clip, rule, captions = _composition(held, framed(canvas.region), canvas.extent, (texture.width * across, texture.height * up), names, metrics, metrics.font(style))
            texture.filter_mode(min(across, up) < 1.0)
            canvas.clipped(clip, partial(pictured, plate, space))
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

    def wiped(self, attached: Attached[Compare], context: bpy.types.Context) -> Option[_Wipe]:
        """Returns a shown wipe with the frame and visible frame middle from the frame origin."""
        match self.compared(attached, context), context.area, context.region:
            case Some(held), bpy.types.Area() as area, bpy.types.Region() as region if (mode := Mode[held.mode]) is not Mode.SIDE_BY_SIDE:
                frame = framed(region)
                visible = frame.intersection(Canvas.of(area, region).extent)
                return Some(_Wipe(held, frame, visible, int(mode is Mode.HORIZONTAL_WIPE))).filter(lambda wipe: min(wipe.visible.width, wipe.visible.height) > 0.0)
            case _:
                return NOTHING

    @staticmethod
    def handle(state: _Wipe) -> Outcome[Option[Matrix]]:
        """Places the split handle at the frame origin."""
        return Ok(Some(Matrix.Translation((state.frame.x, state.frame.y, 0.0))))

    def moved(self, attached: Attached[Compare], context: bpy.types.Context, values: tuple[float, ...]) -> Outcome[None]:
        """Writes the split the handle's offset along the wipe axis gives."""
        return self.wiped(attached, context).map(lambda wipe: wipe.moved(values)).default_value(Ok(None))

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
            def read(metrics: Metrics) -> Outcome[Option[tuple[Compare, Texture[tuple[str, str]]]]]:
                match self.compared(attached, bpy.context):
                    case Some(compare):
                        return self.read(identity, metrics).map(lambda texture: texture.map(lambda image: (compare, image)))
                    case _:
                        return Ok(NOTHING)

            bind = TargetHandler[_Wipe].vector(read=_Wipe.offset, write=partial(self.moved, attached))
            handle = point_handle(bind, size=HANDLE, space=Some(self.handle))
            return (
                self.showing,
                self.mirroring,
                self.swapping,
                GizmoGroup(key=self.key, space="IMAGE_EDITOR", gizmos=(handle,), read=lambda context: Ok(self.wiped(attached, context)), condition=Some(self.shown)),
                overlaid(read, _draw_compare, self.shown, refreshes),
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
