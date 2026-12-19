"""Wide-gamut and HDR-aware before/after compare in the image editor."""

from collections.abc import Callable, Mapping
from enum import auto, Enum
from functools import cache, cached_property, partial
from typing import Annotated, ClassVar, Final, Self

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
from ...data.rna.snapshots import assigned
from ...settings.attachments import Attached, Attachment
from ..drawing.canvas import Align, Canvas, ColorTransfer, configured, DECODED, draw_batch, DrawType, FontStyle, programs, QUAD, Rect, Shadow, UNCLIPPED
from ..drawing.handlers import Refresh
from ..elements.gizmos import GizmoGroup, point_handle, TargetHandler
from ..layout.members import Member
from ..layout.rows import Layout, native_row, Property
from ..resources.icons import Icon
from ..resources.previews import Texture
from ..resources.theme import Color, display_color, HdrDisplay, Metrics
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


class CompareLayout(msgspec.Struct, frozen=True, kw_only=True):
    """Compare layout in region pixels: the before plate, the clip it draws in, the split rule, and the captions."""

    plate: Rect
    clip: Rect
    rule: Option[Rect]
    captions: tuple[tuple[str, float, float, Align], ...]

    @classmethod
    def of(cls, compare: Compare, frame: Rect, bounds: Rect, size: tuple[float, float], names: tuple[str, str], metrics: Metrics, text: float) -> Self:
        """Lays out the plate inside visible bounds with the before and shown captions on either side of the split."""
        (width, height), right, top = size, bounds.x + bounds.width, bounds.y + bounds.height
        gap, inset = metrics.line(1.0), metrics.margin
        plate = Rect(x=frame.x + (frame.width - width) / 2, y=frame.y + (frame.height - height) / 2, width=width, height=height)
        low, high, left = max(frame.y, bounds.y), min(frame.y + frame.height, top), max(frame.x, bounds.x)
        first, last = reversed(names) if compare.swapped else names
        match Mode[compare.mode]:
            case Mode.SIDE_BY_SIDE:
                beside = msgspec.structs.replace(plate, x=frame.x + frame.width + gap if compare.swapped else frame.x - gap - width)
                outer = (beside.x + inset, Align.START) if compare.swapped else (beside.x + width - inset, Align.END)
                inner = (frame.x + frame.width - inset, Align.END) if compare.swapped else (frame.x + inset, Align.START)
                captions = ((names[0], outer[0], high - inset - text, outer[1]), (names[1], inner[0], high - inset - text, inner[1]))
                return cls(plate=beside, clip=beside, rule=NOTHING, captions=captions)
            case Mode.VERTICAL_WIPE:
                at = frame.x + compare.split * frame.width
                cut = min(max(at, bounds.x), right)
                clip = msgspec.structs.replace(bounds, x=cut, width=right - cut) if compare.swapped else msgspec.structs.replace(bounds, width=cut - bounds.x)
                captions = ((first, at - inset, high - inset - text, Align.END), (last, at + inset, high - inset - text, Align.START))
                rule = Some(Rect(x=at, y=low, width=0.0, height=high - low)) if bounds.x <= at < right and high > low else NOTHING
                return cls(plate=plate, clip=clip, rule=rule, captions=captions if rule.is_some() else ())
            case Mode.HORIZONTAL_WIPE:
                at = frame.y + (1.0 - compare.split) * frame.height
                cut = min(max(at, bounds.y), top)
                clip = msgspec.structs.replace(bounds, height=cut - bounds.y) if compare.swapped else msgspec.structs.replace(bounds, y=cut, height=top - cut)
                captions = ((first, left + inset, at + inset, Align.START), (last, left + inset, at - inset - text, Align.START))
                length = min(frame.right, right) - left
                rule = Some(Rect(x=left, y=at, width=length, height=0.0)) if bounds.y <= at < top and length > 0.0 else NOTHING
                return cls(plate=plate, clip=clip, rule=rule, captions=captions if rule.is_some() else ())
            case Mode.OFF:
                return cls(plate=plate, clip=bounds, rule=NOTHING, captions=())


class CompareOverlay(msgspec.Struct, frozen=True, kw_only=True):
    """Part drawing the wide-gamut / HDR-aware before frame in the editor's display channels, with split rule and captions."""

    draw_type: ClassVar[DrawType] = "POST_PIXEL"
    read: Callable[[Metrics], Outcome[Option[Texture[tuple[str, str]]]]]
    compare: Callable[[bpy.types.Context], Option[Compare]]

    def drawn(self, state: Texture[tuple[str, str]], canvas: Canvas) -> None:
        """Draws the plate preserving wide-gamut and HDR values when HDR display output is active, then rule and captions."""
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
                with Canvas.mapped(msgspec.structs.replace(rule, x=rule.x + dx, y=rule.y + dy)):
                    draw_batch(diagonal_batch(), configured(lines, partial(lines[0].uniform_float, "color", shade)))

            seq.iter(stroked)(strokes)

        def composed(laid: CompareLayout, channels: str, *, preserve_hdr: bool) -> None:
            canvas.clipped(laid.clip, partial(pictured, laid.plate, channels, preserve_hdr=preserve_hdr))
            seq.iter(ruled)(laid.rule.to_list())
            seq.iter(lambda row: canvas.label(row[0], (row[1], row[2]), tint, FontStyle(size=style, align=row[3])))(laid.captions)

        match canvas.space:
            case bpy.types.SpaceImageEditor(display_channels=channels, zoom=zoom, render_scene=render_scene):
                across, up = float(zoom[0]), float(zoom[1])
                match self.compare(bpy.context):
                    case Some(compare):
                        laid = CompareLayout.of(compare, framed(canvas.region), canvas.extent, (texture.width * across, texture.height * up), names, metrics, metrics.font(style))
                        texture.filter_mode(min(across, up) < 1.0)
                        hdr = HdrDisplay.read(bpy.context.window, render_scene or bpy.context.scene)
                        canvas.clipped(canvas.extent, partial(composed, laid, channels, preserve_hdr=hdr.active))
                    case _:
                        return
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

    def screened[T: bpy.types.PropertyGroup](self, call: Call[T], change: Callable[[Compare], Mapping[RnaPath, Value]]) -> Outcome[Answer]:
        """Writes one change of the calling screen's compare."""
        return rooted(bpy.types.Screen, call.context).bind(lambda screen: self.state.read(call.identity, screen)).bind(lambda held: assigned(held, change(held))).map(lambda _: Done())

    def show_compare(self, call: Call[Showing]) -> Outcome[Answer]:
        """Show the before frame in a layout, hiding it while it shows in that layout."""
        wanted = call.properties.mode
        return self.screened(call, lambda held: {("mode",): Mode.OFF.name if held.mode == wanted else wanted})

    def mirror_split(self, call: Call[Empty]) -> Outcome[Answer]:
        """Mirror the wipe across the frame."""
        return self.screened(call, lambda held: {("split",): 1.0 - held.split})

    def swap_sides(self, call: Call[Empty]) -> Outcome[Answer]:
        """Draw the before frame on the other side of the split."""
        return self.screened(call, lambda held: {("swapped",): not held.swapped})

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
                overlaid(CompareOverlay(read=partial(self.read, identity), compare=partial(self.compared, attached)), self.shown, refreshes),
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
