"""Blender's window, whose event loop runs while a case waits."""

from collections.abc import Callable
from time import monotonic

import bpy
from greenlet import getcurrent
import pytest

# --- [TYPES] ----------------------------------------------------------------------------


class Window:
    """Window of a session run with `--mode ui` or `--mode viewport`."""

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
