"""Isolation of the extension loaded by the Blender host harness."""

from types import ModuleType

import bpy

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_installed_extension_runs_alone_offline(addon: ModuleType) -> None:
    """The host keeps only the verified extension enabled throughout the offline session."""
    preferences = bpy.context.preferences
    assert preferences is not None
    assert not bpy.app.online_access
    assert tuple(entry.module for entry in preferences.addons if entry.module.startswith("bl_ext.")) == (addon.__name__,)
