"""Color settings on files Blender cannot yet decode."""

from pathlib import Path

import bpy

from rasm.image_data.sources.tags import ImageTag
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_corrupt_file_has_no_color_tag_until_native_reload_decodes_it(tmp_path: Path) -> None:
    """A failed decode must leave color metadata unavailable until reload."""
    path = tmp_path / "image.png"
    path.touch()
    image = bpy.data.images.load(str(path))
    refused(ImageTag.of(image), Reason.ABSENT)

    source = bpy.data.images.new("Valid source", width=2, height=3)
    source.file_format = "PNG"
    source.filepath_raw = str(path)
    source.save()
    image.reload()

    tag = settled(ImageTag.of(image))
    assert tuple(image.size) == (2, 3)
    assert (tag.colorspace, tag.alpha_mode) == (image.colorspace_settings.name, image.alpha_mode)
