"""Linked geometry and a library of another file, for cases that need either."""

from collections.abc import Callable
from pathlib import Path

import bpy
import pytest

from rasm.blender_host.plugin import BlendFile

# --- [VALUES] ---------------------------------------------------------------------------

pytest_plugins = ("rasm.blender_host.addons", "rasm.blender_host.compositing")

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def linked(scene: bpy.types.Scene) -> Callable[[bpy.types.Mesh | bpy.types.Curve | bpy.types.Curves], bpy.types.Object]:
    """Link a geometric data-block to the current scene under its own name."""

    def place(data: bpy.types.Mesh | bpy.types.Curve | bpy.types.Curves) -> bpy.types.Object:
        obj = bpy.data.objects.new(data.name, data)
        scene.collection.objects.link(obj)
        return obj

    return place


@pytest.fixture
def detached_library(blend_file: BlendFile) -> Callable[[], Path]:
    """Save the source library and start a fresh Main database for importing it."""

    def detach() -> Path:
        blend_file.save()
        bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True)
        return blend_file.path

    return detach
