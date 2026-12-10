"""Session OpenColorIO configuration selected for the running host."""

import sys

import PyOpenColorIO
import pytest

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def ocio_config() -> PyOpenColorIO.Config:
    """Returns Blender's live configuration, or the OCIO default for headless tests."""
    return PyOpenColorIO.GetCurrentConfig() if "bpy" in sys.modules else PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
