"""Isolated OpenColorIO configurations shared by imaging cases."""

from copy import deepcopy

import PyOpenColorIO
import pytest

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def raw_ocio_config() -> PyOpenColorIO.Config:
    """Return a fresh OpenColorIO configuration with only the raw color space."""
    return PyOpenColorIO.Config.CreateRaw()


@pytest.fixture
def raw_display_config(ocio_config: PyOpenColorIO.Config) -> PyOpenColorIO.Config:
    """Restricts a private copy of the config to its Raw view."""
    config = deepcopy(ocio_config)
    config.setActiveViews("Raw")
    return config


@pytest.fixture
def display_interchange_config() -> PyOpenColorIO.Config:
    """Supplies a private config with a CIE XYZ D65 display interchange space."""
    config = PyOpenColorIO.Config()
    config.setVersion(2, 0)
    interchange = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name="CIE-XYZ-D65")
    config.addColorSpace(interchange)
    config.setRole(PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY, interchange.getName())
    return config
