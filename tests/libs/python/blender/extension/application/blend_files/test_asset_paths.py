"""Library registration and linked image paths."""

from pathlib import Path

import bpy

from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.blend_files.paths import relocate_paths
from rasm.blend_files.registration import ExtensionLibrary
from rasm.blender_host.plugin import BlendFile, Extension
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_asset_library_registration_owns_the_native_preferences_row(extension: Extension) -> None:
    """The preferences entry lasts exactly as long as the registration."""
    library = ExtensionLibrary(name="Studio Assets", folder="studio_assets")
    preferences = bpy.context.preferences
    assert preferences is not None
    rows = preferences.filepaths.asset_libraries

    with Registration(extension.package, (library,), log=Telemetry).opened() as scope:
        active = settled(scope)
        expected = library.library(active).folder
        assert tuple(Path(row.path) for row in rows if isinstance(row, bpy.types.PreferencesAssetLibrary) and row.name == library.name) == (expected,)
        assert expected is not None
        assert expected.is_dir()

    assert all(row.name != library.name for row in rows)


def test_relink_restores_relative_and_absolute_native_image_paths(blend_file: BlendFile) -> None:
    """Closing a relink must restore both path spellings."""
    blend_file.save()
    source, target = (blend_file.path.parent / folder for folder in ("textures", "relocated"))
    relative = bpy.data.images.new("Relative image", width=2, height=2)
    absolute = bpy.data.images.new("Absolute image", width=2, height=2)
    elsewhere = bpy.data.images.new("Unrelated image", width=2, height=2)
    originals = ("//textures/wood.png", str(source / "mask.png"), "//other/reference.png")
    for image, path in zip((relative, absolute, elsewhere), originals, strict=True):
        image.source = "FILE"
        image.filepath = path

    edits = relocate_paths(source, target)
    assert tuple(image.filepath for image in (relative, absolute, elsewhere)) == ("//relocated/wood.png", str(target / "mask.png"), originals[2])

    edits.undo()
    assert tuple(image.filepath for image in (relative, absolute, elsewhere)) == originals
