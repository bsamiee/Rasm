"""What drawings put into a framebuffer, and the order text is drawn in."""

from pathlib import Path

import bpy
import gpu
import numpy
import pytest

from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.framebuffer import pixel_projection, read_pixels
from rasm.addons.drawing.geometry import Geometry
from rasm.addons.drawing.offscreen import Offscreen
from rasm.addons.drawing.state import depth_tested
from rasm.addons.drawing.text import visual_order
from rasm.addons.theme import CLEAR
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.windows import Window
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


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
    made.pixels.foreach_set(numpy.tile(texel, 16))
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


@pytest.mark.parametrize(
    "text, drawn",
    [
        ("سلام", "\N{ARABIC LETTER MEEM ISOLATED FORM}\N{ARABIC LIGATURE LAM WITH ALEF FINAL FORM}\N{ARABIC LETTER SEEN INITIAL FORM}"),
        ("سَم", "\N{ARABIC LETTER MEEM FINAL FORM}\N{ARABIC LETTER SEEN INITIAL FORM}\N{ARABIC FATHA}"),
        ("نور (EV)", "(EV) \N{ARABIC LETTER REH ISOLATED FORM}\N{ARABIC LETTER WAW FINAL FORM}\N{ARABIC LETTER NOON INITIAL FORM}"),
        ("Lens نور (EV)", "Lens \N{ARABIC LETTER REH ISOLATED FORM}\N{ARABIC LETTER WAW FINAL FORM}\N{ARABIC LETTER NOON INITIAL FORM} (EV)"),
        ("גל 35", "35 \N{HEBREW LETTER LAMED}\N{HEBREW LETTER GIMEL}"),
    ],
    ids=["joined", "marked", "bracketed", "within Latin", "numbered"],
)
def test_text_is_drawn_in_visual_order(text: str, drawn: str) -> None:
    """Letters join and run from right to left, with brackets turned and numbers as they are read."""
    assert visual_order(text) == drawn
