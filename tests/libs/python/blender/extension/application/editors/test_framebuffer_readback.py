"""Framebuffer depth readback and storage lifetime."""

import gpu
from gpu_extras.batch import batch_for_shader
import numpy

from rasm.editors.drawing.framebuffer import pixel_projection, read_pixels
from rasm.editors.drawing.offscreen import Offscreen
from rasm.editors.drawing.state import depth_tested
from rasm.editors.rectangles import Rect
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_depth_capture_owns_pixels_after_native_buffer_reuse() -> None:
    """A second read must leave the first depth capture intact."""
    surface = Offscreen(width=3, height=2)
    with surface.opened() as target, pixel_projection(settled(target)) as framebuffer:
        buffer = gpu.types.Buffer("FLOAT", (surface.height + 1, surface.width))
        framebuffer.clear(depth=0.25)
        shader = gpu.shader.from_builtin("UNIFORM_COLOR")
        upper_row = ((1, 1, 0), (3, 1, 0), (1, 2, 0), (3, 2, 0))
        with depth_tested("ALWAYS", write=True):
            shader.uniform_float("color", (1.0, 1.0, 1.0, 1.0))
            batch_for_shader(shader, "TRI_STRIP", {"pos": upper_row}).draw(shader)
        crop = Rect(1, 0, 2, 2)
        first = settled(read_pixels(crop, depth=True, data=buffer))
        framebuffer.clear(depth=0.75)
        second = settled(read_pixels(crop, depth=True, data=buffer))

    numpy.testing.assert_allclose(first, ((0.5, 0.5), (0.25, 0.25)), atol=1e-7)
    numpy.testing.assert_allclose(second, numpy.full((2, 2), 0.75), atol=1e-7)
