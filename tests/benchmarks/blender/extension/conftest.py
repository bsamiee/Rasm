"""Shared Blender host fixtures for `rasm-bench-blender-extension` suites."""

import bpy
import pytest

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def scene() -> bpy.types.Scene:
    """Returns the active factory-empty Blender scene."""
    current = bpy.context.scene
    assert current is not None
    return current
