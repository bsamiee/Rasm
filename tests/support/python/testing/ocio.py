"""OpenColorIO configuration for pytest sessions."""

from collections.abc import Callable
from copy import deepcopy
import sys

import PyOpenColorIO
import pytest


def _configured[T](current: Callable[[], T], builtin: Callable[[str], T], /) -> Callable[[], T]:
    def config() -> T:
        return deepcopy(current()) if sys.modules.get("bpy") is not None else builtin("ocio://default")

    return config


ocio_config = pytest.fixture(scope="session", name="ocio_config")(_configured(PyOpenColorIO.GetCurrentConfig, PyOpenColorIO.Config.CreateFromBuiltinConfig))
