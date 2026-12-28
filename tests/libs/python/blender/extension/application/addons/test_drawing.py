"""What drawings put into a framebuffer, the order text is drawn in, and when a drawing over an editor shows."""

from pathlib import Path

import bpy
from expression import NOTHING, Ok, Option, Some
import gpu
from gpu_extras.batch import batch_for_shader
import numpy
import pytest

from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.framebuffer import depth_tested, pixel_projection, read_pixels
from rasm.addons.drawing.offscreen import Offscreen
from rasm.addons.drawing.overlays import Overlay, RedrawSignal
from rasm.addons.drawing.shaders import Geometry
from rasm.addons.drawing.text import visual_order
from rasm.addons.rectangles import Rect
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.theme import CLEAR, Metrics
from rasm.blender_host.addons import Registered
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import BlendFile
from rasm.blender_host.windows import Window
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [PIXELS]


def test_clip_planes_of_a_view_cut_lines_and_points(window: Window) -> None:
    """A plane keeping x above 8 cuts a line there and hides the point before it."""
    area, region = window.area()
    view = region.data
    assert isinstance(view, bpy.types.RegionView3D)
    view.clip_planes = ((1.0, 0.0, 0.0, -8.0), *((0.0, 0.0, 0.0, 1.0),) * 5)
    view.use_clip_planes = True
    canvas = Canvas.of(area, region, "POST_VIEW")
    surface = Offscreen(width=16, height=8)

    with surface.opened() as target, pixel_projection(settled(target)) as framebuffer, canvas.drawn(), depth_tested("NONE"):
        gpu.matrix.load_projection_matrix(gpu.matrix.get_projection_matrix() @ view.view_matrix.inverted())
        gpu.matrix.load_matrix(view.view_matrix)
        framebuffer.clear(color=CLEAR)
        canvas.draw(Geometry.of("LINES", ((0.0, 2.0), (16.0, 2.0)), width=2.0))
        canvas.draw(Geometry.of("POINTS", ((4.0, 6.0), (12.0, 6.0)), width=2.0))
        drawn = settled(read_pixels(surface.bounds))[..., 3] > 0.5

    numpy.testing.assert_array_equal(drawn[4:].any(axis=0), numpy.arange(16) >= 8)
    assert drawn[:4, (4, 12)].any(axis=0).tolist() == [False, True]


def test_image_no_editor_has_shown_is_drawn_with_its_straight_alpha(tmp_path: Path) -> None:
    """An image loaded from a PNG file, whose alpha is straight, covers an empty target by its alpha."""
    texel = numpy.asarray((200, 100, 50, 128), dtype=numpy.float32) / 255.0
    made = bpy.data.images.new("Leaf", 4, 4, alpha=True)
    made.pixels.foreach_set(memoryview(numpy.tile(texel, 16)))
    made.filepath_raw, made.file_format = str(tmp_path / "leaf.png"), "PNG"
    made.save()
    image = bpy.data.images.load(made.filepath_raw)
    assert not image.has_data
    surface = Offscreen(width=4, height=4)

    with surface.opened() as target, pixel_projection(settled(target)) as framebuffer, depth_tested("NONE"):
        framebuffer.clear(color=CLEAR)
        Canvas.image(image, surface.bounds)
        drawn = settled(read_pixels(surface.bounds))

    assert_pixels_close(drawn, numpy.broadcast_to(texel * (*(texel[3],) * 3, 1.0), (4, 4, 4)).astype(numpy.float32), atol=2.0 / 255.0, label="straight-alpha")


def test_depth_read_through_a_shared_buffer_outlasts_the_next_read() -> None:
    """Two reads of a crop through one buffer, larger than either, each keep their own depth, the top row first."""
    surface = Offscreen(width=3, height=2)
    with surface.opened() as target, pixel_projection(settled(target)) as framebuffer:
        buffer = gpu.types.Buffer("FLOAT", (surface.height + 1, surface.width))
        crop = Rect(1, 0, 2, 2)
        framebuffer.clear(depth=0.25)
        shader = gpu.shader.from_builtin("UNIFORM_COLOR")
        with depth_tested("ALWAYS", write=True):
            shader.uniform_float("color", (1.0, 1.0, 1.0, 1.0))
            batch_for_shader(shader, "TRI_STRIP", {"pos": ((1, 1, 0), (3, 1, 0), (1, 2, 0), (3, 2, 0))}).draw(shader)
        first = settled(read_pixels(crop, depth=True, data=buffer))
        framebuffer.clear(depth=0.75)
        second = settled(read_pixels(crop, depth=True, data=buffer))

    numpy.testing.assert_allclose(first, ((0.5, 0.5), (0.25, 0.25)), atol=1e-7)
    numpy.testing.assert_allclose(second, numpy.full((2, 2), 0.75), atol=1e-7)


# --- [TEXT]


@pytest.mark.parametrize(
    "text, drawn",
    [
        ("سلام", "\N{ARABIC LETTER MEEM ISOLATED FORM}\N{ARABIC LIGATURE LAM WITH ALEF FINAL FORM}\N{ARABIC LETTER SEEN INITIAL FORM}"),
        ("سَم", "\N{ARABIC LETTER MEEM FINAL FORM}\N{ARABIC LETTER SEEN INITIAL FORM}\N{ARABIC FATHA}"),
        ("نور (EV)", "(EV) \N{ARABIC LETTER REH ISOLATED FORM}\N{ARABIC LETTER WAW FINAL FORM}\N{ARABIC LETTER NOON INITIAL FORM}"),
        ("Lens نور (EV)", "Lens \N{ARABIC LETTER REH ISOLATED FORM}\N{ARABIC LETTER WAW FINAL FORM}\N{ARABIC LETTER NOON INITIAL FORM} (EV)"),
    ],
    ids=["joined", "marked", "bracketed", "within Latin"],
)
def test_text_is_drawn_in_visual_order(text: str, drawn: str) -> None:
    """Letters join and run from right to left, a mark after its letter, with brackets turned in right-to-left text alone."""
    assert visual_order(text) == drawn


# --- [OVERLAYS]


def test_drawing_under_the_pointer_survives_file_reload(registered: Registered, window: Window, blend_file: BlendFile) -> None:
    """A drawing under the pointer is drawn again in the window of a reopened file."""
    drawn: list[bool] = []
    registered((Overlay(area=AreaQuery(space=bpy.types.SpaceView3D), read=lambda _metrics: Ok(Some(True)), draw=lambda state, _canvas: drawn.append(state), respect_overlays=False, cursor="VIEW_3D"),))

    def pointed() -> None:
        drawn.clear()
        _, region = window.area()
        window.native.event_simulate(type="MOUSEMOVE", value="NOTHING", x=region.x + region.width // 2, y=region.y + region.height // 2)
        window.until(lambda: bool(drawn))

    pointed()
    blend_file.reload()
    window.step()
    pointed()


def test_drawing_is_erased_once_its_condition_ends(registered: Registered, window: Window, scene: bpy.types.Scene) -> None:
    """A trigger redraws the editor although the condition of its drawing no longer holds."""
    drawn: list[bool] = []
    redrawn: list[bool] = []
    signal = RedrawSignal()

    def seen(_metrics: Metrics) -> Outcome[Option[bool]]:
        redrawn.append(True)
        return Ok(NOTHING)

    views = AreaQuery(space=bpy.types.SpaceView3D)
    falling = AreaQuery(space=bpy.types.SpaceView3D, shows=Equals(descriptor=Descriptor.of(bpy.types.Scene, "use_gravity", bpy.types.BoolProperty)))
    registered((
        Overlay(area=views, read=seen, draw=lambda _state, _canvas: None, respect_overlays=False),
        Overlay(area=falling, read=lambda _metrics: Ok(Some(True)), draw=lambda state, _canvas: drawn.append(state), triggers=(signal,), respect_overlays=False),
    ))
    settled(signal.fired())
    window.until(lambda: bool(drawn))

    scene.use_gravity = False
    window.step(0.2)
    drawn.clear()
    redrawn.clear()
    settled(signal.fired())
    window.until(lambda: bool(redrawn))
    assert not drawn
