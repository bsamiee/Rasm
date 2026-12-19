"""Native Image Editor controls for viewing original pixels, magnifying detail, and hiding chrome."""

from collections.abc import Callable
from contextlib import nullcontext
from enum import IntEnum
from functools import cache, partial
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
import gpu
from gpu_extras.batch import batch_for_shader
import msgspec

from rasm.blender.commands.modal import Modal, Travel
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator
from rasm.blender.data.ids.references import Handle
from rasm.blender.data.lifecycle.registration import Resource
from rasm.blender.data.rna.conditions import Setting
from rasm.blender.data.rna.descriptors import Descriptor, Value, written
from rasm.blender.data.rna.paths import RnaPath, rooted
from rasm.blender.data.rna.snapshots import assigned, Snapshot
from rasm.blender.render.color.spaces import NO_LOOK
from rasm.blender.render.outputs.results import active_render_slot
from rasm.blender.ui.drawing.canvas import Align, Canvas, ColorTransfer, configured, draw_batch, FontStyle, QUAD, Rect, UNCLIPPED
from rasm.blender.ui.resources.theme import Color
from rasm.blender.ui.screens.areas import AreaRef, Located, reached, render_viewer_image
from rasm.records.faults import Fault, joined, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [STATE] ----------------------------------------------------------------------------

IMAGE_SPACE: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("IMAGE_EDITOR",))
NEUTRAL_VIEW: Final = MappingProxyType[RnaPath, Value]({
    ("view_settings", key): value for key, value in (("look", NO_LOOK), ("exposure", 0.0), ("gamma", 1.0), ("use_white_balance", False), ("use_curve_mapping", False))
})
VIEW_DESCRIPTORS: Final = tuple(Descriptor.of(bpy.types.Scene, path, bpy.types.Property) for path in NEUTRAL_VIEW)
CHROME: Final = tuple(
    (Descriptor.of(bpy.types.SpaceImageEditor, (name,), bpy.types.BoolProperty), usual)
    for name, usual in (("show_region_header", True), ("show_region_toolbar", False), ("show_region_ui", True), ("show_region_tool_header", False))
)
CHROME_STATE: Final = Resource[dict[tuple[AreaRef, int], dict[RnaPath, Value]]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _: {}))

# --- [TYPES] ----------------------------------------------------------------------------

type Restore = Callable[[], Outcome[None]]
type Original = tuple[Restore, bool]


# --- [MODELS] ---------------------------------------------------------------------------


class LoupeZoom(IntEnum):
    """Cursor loupe magnification factors cycling 1:1, 2:1, and 4:1."""

    X1 = 1
    X2 = 2
    X4 = 4

    @property
    def caption(self) -> str:
        """Image pixels per source pixel."""
        return f"{self.value}:1"


class LoupeState(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Cached full-resolution texture and magnification read by the loupe shader."""

    texture: gpu.types.GPUTexture
    zoom: LoupeZoom
    transfer: ColorTransfer

    def drawn(self, canvas: Canvas) -> None:
        """Draws the circular `POST_PIXEL` loupe at the cursor sampling the cached full-resolution texture."""
        diameter = min(canvas.metrics.unit * 8.0, 0.75 * min(canvas.extent.width, canvas.extent.height))
        match canvas.pointer:
            case Some((x, y)) if canvas.extent.contains(x, y) and diameter > 4.0:
                view = canvas.region.view2d.region_to_view(x, y)
                u, v = float(view[0]), float(view[1])
                match u, v:
                    case _ if 0.0 <= u <= 1.0 and 0.0 <= v <= 1.0:
                        canvas.clipped(canvas.extent, partial(self.draw_sample, canvas, (x, y), (u, v), diameter))

    def draw_sample(self, canvas: Canvas, center: tuple[float, float], uv: tuple[float, float], diameter: float, /) -> None:
        """Composites the magnifier and its caption at a visible image coordinate."""
        wx, wy = center
        uv_span = (diameter / (self.zoom * self.texture.width), diameter / (self.zoom * self.texture.height))
        border = canvas.metrics.line(1.5)
        rect = Rect(x=wx - 0.5 * diameter, y=wy - 0.5 * diameter, width=diameter, height=diameter)
        shader, quad = loupe_program()
        ring: Color = (1.0, 1.0, 1.0, 0.85)
        with Canvas.mapped(rect), Canvas.blended("ALPHA_PREMULT"):
            draw_batch(
                quad,
                configured(
                    (shader, UNCLIPPED),
                    partial(shader.uniform_sampler, "image", self.texture),
                    partial(shader.uniform_float, "uvBox", (*uv, *uv_span)),
                    partial(shader.uniform_float, "size", (diameter, border)),
                    partial(shader.uniform_bool, "encode", self.transfer is ColorTransfer.LINEAR_TO_SRGB),
                    partial(shader.uniform_float, "borderColor", ring),
                ),
            )
        label_size = float(canvas.metrics.scaled(9.0))
        canvas.label(self.zoom.caption, (wx, rect.y - label_size - float(canvas.metrics.scaled(3.0))), ring, FontStyle(size=label_size, align=Align.CENTER))


# --- [OPERATIONS] -----------------------------------------------------------------------


def displayed_slot(scene: bpy.types.Scene | None, space: bpy.types.SpaceImageEditor, /) -> Option[tuple[bpy.types.Scene, int, str]]:
    """Returns the native render slot and its owning scene when the editor shows its Render Result."""
    match space.render_scene if space.is_render_viewer else scene:
        case bpy.types.Scene(render_image=bpy.types.Image(type="RENDER_RESULT") as image) as owner if render_viewer_image(owner, space) == Some(image):
            return active_render_slot(owner, space).map(lambda slot: (owner, *slot))
        case _:
            return NOTHING


@cache
def loupe_program() -> tuple[gpu.types.GPUShader, gpu.types.GPUBatch]:
    """Compiles the circular pixel-loupe `POST_PIXEL` shader and unit quad once per extension session."""
    vertex = "void main() { local = pos; gl_Position = ModelViewProjectionMatrix * vec4(pos, 0.0, 1.0); }"
    fragment = """
vec3 linear_to_srgb(vec3 c) {
    vec3 clamped = max(c, vec3(0.0));
    return mix(clamped * 12.92, 1.055 * pow(clamped, vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), clamped));
}

void main() {
    float diameter = size.x;
    float border_width = size.y;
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
        fill_rgb = encode ? linear_to_srgb(sample_rgba.rgb) : sample_rgba.rgb;
    }
    vec2 px_offset = abs(delta * diameter);
    bool cross = ((px_offset.x <= 0.75 && px_offset.y >= 3.0 && px_offset.y <= 9.0) || (px_offset.y <= 0.75 && px_offset.x >= 3.0 && px_offset.x <= 9.0));
    vec3 interior = cross ? mix(fill_rgb, borderColor.rgb, 0.65) : fill_rgb;
    float rim = clamp(0.5 + (dist - (radius - border_width)) / px, 0.0, 1.0) * borderColor.a;
    vec3 rgb = mix(interior, borderColor.rgb, rim);
    fragColor = vec4(rgb * inside, inside);
}
"""
    interface = gpu.types.GPUStageInterfaceInfo("pixel_loupe")
    interface.smooth("VEC2", "local")
    info = gpu.types.GPUShaderCreateInfo()
    info.sampler(0, "FLOAT_2D", "image")
    info.vertex_in(0, "VEC2", "pos")
    info.vertex_out(interface)
    info.push_constant("MAT4", "ModelViewProjectionMatrix")
    info.push_constant("VEC4", "uvBox")
    info.push_constant("VEC2", "size")
    info.push_constant("BOOL", "encode")
    info.push_constant("VEC4", "borderColor")
    info.fragment_out(0, "VEC4", "fragColor")
    info.vertex_source(vertex)
    info.fragment_source(fragment)
    shader = gpu.shader.create_from_info(info)
    return shader, batch_for_shader(shader, "TRI_STRIP", {"pos": QUAD})


# --- [COMMANDS] -------------------------------------------------------------------------


def restore_stage(ref: Option[AreaRef], address: int, stage: "rna_enums.SpaceImageRenderStageItems") -> Outcome[None]:
    """Restores the editor that owned the render stage, including an inactive space."""

    def reapply(live: Located) -> Outcome[None]:
        editor = next((space for space in live.area.spaces if space.as_pointer() == address), None)
        return written(editor, ("render_stage",), stage).map(lambda _: live.area.tag_redraw()) if isinstance(editor, bpy.types.SpaceImageEditor) else Ok(None)

    return reached(ref, reapply)


def restore_view(ref: Option[AreaRef], scene: Handle[bpy.types.Scene], prior: Snapshot) -> Outcome[None]:
    """Restores the captured view settings and redraws the originating region."""
    return scene.resolve().bind(lambda owner: prior.apply(owner).outcome).map(lambda _: seq.iter(lambda live: live.area.tag_redraw())(ref.bind(Located.resolve).to_list()))


def begin_original(context: bpy.types.Context, travel: Travel) -> Outcome[Original]:
    """Temporarily shows the layer render or neutralizes a static image's view."""

    def entered(at: Located, space: bpy.types.SpaceImageEditor) -> Outcome[Original]:
        ref = at.ref

        def redraw(release: Restore) -> Original:
            at.area.tag_redraw()
            return release, travel.type == "BACK_SLASH"

        if (space.is_render_viewer or space.has_render_stages) and not space.is_property_readonly("render_stage"):
            restore = partial(restore_stage, ref, space.as_pointer(), space.render_stage)
            return written(space, ("render_stage",), "LAYERS").map(lambda _: redraw(restore))
        if space.image is None:
            return Error(Fault.of(Reason.ABSENT, space, member="image"))

        def neutralized(scene: bpy.types.Scene, prior: Snapshot) -> Outcome[Original]:
            restore = partial(restore_view, ref, Handle.of(scene), prior)
            match assigned(scene, NEUTRAL_VIEW):
                case Ok():
                    return Ok(redraw(restore))
                case Error(faults):
                    return Error((*faults, *restore().swap().default_value(())))

        def capture(scene: bpy.types.Scene) -> Outcome[Original]:
            return Snapshot.capture(scene, Some(VIEW_DESCRIPTORS), inactive=True).bind(partial(neutralized, scene))

        return rooted(bpy.types.Scene, context).bind(capture)

    return joined(entered, Located.current(context), rooted(bpy.types.SpaceImageEditor, context))


def handle_original(_context: bpy.types.Context, state: Original, event: bpy.types.Event) -> Outcome[tuple[Original, "rna_enums.OperatorReturnItems"]]:
    """Ends a keyboard hold on release and a button preview on the next click."""
    match state[1], event.type, event.value:
        case (True, "BACK_SLASH", "RELEASE") | (False, "LEFTMOUSE" | "RET", "PRESS"):
            return Ok((state, "FINISHED"))
        case (_, "ESC" | "RIGHTMOUSE", "PRESS") | (_, "WINDOW_DEACTIVATE", _):
            return Ok((state, "CANCELLED"))
        case _:
            return Ok((state, "PASS_THROUGH"))


@Operator.of(Empty, condition=Some(IMAGE_SPACE), options=frozenset(), invoke=Some(Modal(begin=begin_original, event=Some(handle_original), release=Some(lambda state: state[0]()))))
def hold_original(_call: Call[Empty]) -> Outcome[Answer]:
    """Preview the original until you click again, or hold Backslash."""
    return Ok(Done())


@Operator.of(Empty, condition=Some(IMAGE_SPACE), options=frozenset())
def toggle_chrome(call: Call[Empty]) -> Outcome[Answer]:
    """Toggles Image Editor regions, restoring the prior configuration in this area."""

    def toggled(at: Located, space: bpy.types.SpaceImageEditor) -> Outcome[Answer]:
        saved = CHROME_STATE[call.identity]
        current = {member.path: member.read(space) for member, _ in CHROME}
        visible = any(current.values())

        def applied(ref: AreaRef) -> Outcome[Answer]:
            key = (ref, space.as_pointer())

            def completed(_: None) -> Answer:
                match visible:
                    case True:
                        saved[key] = current
                    case False:
                        saved.pop(key, None)
                at.area.tag_redraw()
                return Done()

            desired = dict.fromkeys(current, False) if visible else saved.get(key, {member.path: usual for member, usual in CHROME})
            return assigned(space, desired).map(completed)

        return at.ref.to_result_with(lambda: Fault.of(Reason.ABSENT, at.area, member="editor area")).bind(applied)

    return joined(toggled, Located.current(call.context), rooted(bpy.types.SpaceImageEditor, call.context))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CHROME_STATE", "IMAGE_SPACE", "LoupeState", "LoupeZoom", "displayed_slot", "hold_original", "loupe_program", "toggle_chrome"]
