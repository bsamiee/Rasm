"""Geometry linked to the scene under test."""

from collections.abc import Callable

import bpy
import pytest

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
