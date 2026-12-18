"""OpenColorIO configuration for pytest sessions."""

import copy
import sys

import PyOpenColorIO
import pytest


@pytest.fixture(scope="session")
def ocio_config() -> PyOpenColorIO.Config:
    """Snapshot Blender's active config on first use. Standalone sessions use `ocio://default`."""
    return copy.deepcopy(PyOpenColorIO.GetCurrentConfig()) if sys.modules.get("bpy") is not None else PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
