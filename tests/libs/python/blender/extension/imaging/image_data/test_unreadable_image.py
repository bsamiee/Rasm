"""Color settings on files Blender cannot yet decode."""

from pathlib import Path

import bpy
import PyOpenColorIO

from rasm.image_data.images import image_colorspace
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_corrupt_file_has_no_color_space_until_native_reload_decodes_it(tmp_path: Path) -> None:
    """A failed decode must leave color metadata unavailable until reload."""
    path = tmp_path / "image.png"
    path.touch()
    image = bpy.data.images.load(str(path))
    config = PyOpenColorIO.GetCurrentConfig()
    refused(image_colorspace(image, config), Reason.ABSENT)

    source = bpy.data.images.new("Valid source", width=2, height=3)
    source.file_format = "PNG"
    source.filepath_raw = str(path)
    source.save()
    image.reload()

    assert settled(image_colorspace(image, config)).getName() == image.colorspace_settings.name
    assert tuple(image.size) == (2, 3)
