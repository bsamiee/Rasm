"""Cursor magnifier sampling original device pixels in the Image Editor."""

from enum import IntEnum
from functools import cache, partial

from expression import Some
import gpu
from gpu_extras.batch import batch_for_shader
import msgspec
import numpy

from rasm.blender.ui.drawing.canvas import Align, Canvas, ColorTransfer, configured, draw_batch, FontStyle, QUAD, Rect, UNCLIPPED
from rasm.blender.ui.resources.theme import Color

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
    """Cached full-resolution texture and magnification read by the `CursorOverlay` loupe shader."""

    texture: gpu.types.GPUTexture
    zoom: LoupeZoom
    transfer: ColorTransfer

    def drawn(self, canvas: Canvas) -> None:
        """Draws the circular `POST_PIXEL` loupe at the cursor sampling the cached full-resolution texture."""
        diameter = min(canvas.metrics.unit * 8.0, 0.75 * min(canvas.extent.width, canvas.extent.height))
        match canvas.pointer:
            case Some((wx, wy)) if canvas.extent.contains(wx, wy) and diameter > 4.0:
                uv = numpy.asarray(canvas.region.view2d.region_to_view(wx - canvas.region.x, wy - canvas.region.y), dtype=numpy.float64)
                u, v = map(float, uv)
                match u, v:
                    case _ if 0.0 <= u <= 1.0 and 0.0 <= v <= 1.0:
                        self.draw_sample(canvas, (wx, wy), (u, v), diameter)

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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LoupeState", "LoupeZoom", "loupe_program"]
