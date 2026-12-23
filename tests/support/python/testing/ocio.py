"""OpenColorIO configuration for pytest sessions."""

from copy import deepcopy
import sys

import PyOpenColorIO
import pytest

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def ocio_config() -> object:
    """Owns a copy of Blender's active config or opens the built-in working config."""
    return deepcopy(PyOpenColorIO.GetCurrentConfig()) if sys.modules.get("bpy") is not None else PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
