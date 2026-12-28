"""Line drawings whose pens hold on the page."""

from pathlib import Path

import bpy
import numpy
import pytest

from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import emission_plane
from rasm.datablocks.rna.writes import write
from rasm.render.execution.render import render, RenderCall
from rasm.render.view_layers.line_art import LineArt, Pen
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_pens_keep_their_width_at_any_distance_and_dash_what_is_hidden(camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Draw two squares that look equally large from 4 and 12 meters, with a small one behind the near one, on a page of 1 mm a pixel."""
    scene = camera_scene
    output = {"resolution_x": 400, "resolution_y": 200, "resolution_percentage": 50, "ppm_base": 1.0, "ppm_factor": 2000.0, "film_transparent": True, "filepath": str(tmp_path / "drawing")}
    settled(write(scene.render, {"engine": "BLENDER_WORKBENCH", **output}))
    settled(write(scene.render.image_settings, {"file_format": "OPEN_EXR", "color_mode": "RGBA", "color_depth": "32"}))
    settled(write(scene.display, {"shading.light": "FLAT", "shading.color_type": "MATERIAL"}))
    for name, size, location in (("Near", 1.0, (-0.7, 0.0, -4.0)), ("Far", 3.0, (2.1, 0.0, -12.0)), ("Behind", 0.5, (-0.875, 0.0, -5.0))):
        plane, _ = emission_plane(scene, size=size, name=name)
        plane.location = location
        material = plane.active_material
        assert material is not None
        material.diffuse_color = (1.0, 1.0, 1.0, 1.0)
    contours = frozenset({"use_contour"})
    pens = LineArt(pens=(Pen(name="Edges", kinds=contours, width=0.004), Pen(name="Hidden", kinds=contours, width=0.002, hidden=(1, 8), dash=(0.008, 0.004))))

    drawing = settled(pens.write(scene, "probe"))
    (file,) = settled(render(scene, RenderCall(write=True), namespace="probe"))

    pixels = read_exr(Path(file.path))
    ink = pixels[..., 3] - pixels[..., 0]
    assert [float(part.sum()) for part in numpy.split(ink[25], (51, 100, 149))] == pytest.approx([4.0] * 4, abs=0.6)
    hidden = ink[33:40, 40:62].max(axis=0) > 0.5
    assert hidden.any()
    assert not hidden.all()
    assert settled(LineArt.read(drawing, "probe")) == pens


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
