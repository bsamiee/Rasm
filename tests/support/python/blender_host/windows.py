"""Blender's window, whose event loop runs while a case waits."""

from collections.abc import Callable
from time import monotonic

import bpy
from greenlet import getcurrent
import numpy
from numpy.typing import NDArray
import pytest

# --- [TYPES] ----------------------------------------------------------------------------


class Window:
    """Window of the Blender a case runs in."""

    @property
    def native(self) -> bpy.types.Window:
        """Read the window anew, as opening a file replaces it."""
        manager = bpy.context.window_manager
        assert manager is not None
        return manager.windows[0]

    def area(self, space_type: str = "VIEW_3D", /) -> tuple[bpy.types.Area, bpy.types.Region]:
        """Return the first editor of a type and the region holding its content."""
        shown = tuple((area, region) for area in self.native.screen.areas if area.type == space_type for region in area.regions if region.type == "WINDOW")
        assert shown, f"The window shows no {space_type}"
        return shown[0]

    def pixels(self, space_type: str = "VIEW_3D", /) -> NDArray[numpy.float32]:
        """Draw the first editor of a type anew, and return what its content region shows as `(height, width, 4)` from 0 to 1, top row first."""
        _, region = self.area(space_type)
        region.tag_redraw()
        self.step()
        shown: object = self.native.screenshot(region=((region.x, region.y), (region.x + region.width, region.y + region.height)))
        assert isinstance(shown, memoryview)
        return numpy.asarray(shown, dtype=numpy.float32)[::-1] / numpy.float32(255)

    @staticmethod
    def step(interval: float = 0.0, /) -> None:
        """Let Blender's event loop run, for `interval` seconds or one pass, leaving the greenlet its timer runs pytest in."""
        blender = getcurrent().parent
        assert blender is not None
        blender.switch(interval)

    def until(self, ready: Callable[[], bool], /, *, timeout: float = 5.0, interval: float = 0.0, describe: Callable[[], object] | None = None) -> None:
        """Let the event loop run until `ready()` holds, and fail the case after `timeout` seconds with what `describe()` returns."""
        __tracebackhide__ = True
        deadline = monotonic() + timeout
        while not ready():
            if monotonic() >= deadline:
                pytest.fail(f"Still waiting after {timeout:g} s{'' if describe is None else f': {describe()!r}'}")
            self.step(interval)


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def window() -> Window:
    """Give Blender's window once the case's new file shows in it."""
    opened = Window()
    opened.step()
    return opened


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


@pytest.hookimpl(tryfirst=True, optionalhook=True)
def pytest_timeout_set_timer() -> bool:
    """Leave the case's limit to the watch that ends Blender, as an alarm between two steps would raise in Blender's own Python."""
    return True


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Window"]
