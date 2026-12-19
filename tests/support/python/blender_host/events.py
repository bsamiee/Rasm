"""Blender event-loop integration for timer-driven test generators."""

from collections.abc import Callable, Generator
from itertools import repeat
from time import monotonic

import bpy
import pytest

# --- [SERVICES] -------------------------------------------------------------------------


class UiPump:
    """Timer-driven event pump for `@pytest.mark.blender_ui` generator tests inside Blender's main loop."""

    @property
    def window(self) -> bpy.types.Window:
        """Read the window in the current Blender event."""
        return active_window()

    @staticmethod
    def step(count: int = 1, /, *, interval: float = 0.0) -> Generator[float]:
        """Yields control back to Blender's main loop for `count` passes."""
        yield from repeat(interval, count)

    @staticmethod
    def until(ready: Callable[[], bool], /, *, timeout: float = 5.0, interval: float = 0.0, describe: Callable[[], object] | None = None) -> Generator[float]:
        """Pumps Blender's main loop until `ready()` returns true or `timeout` seconds elapse."""
        deadline = monotonic() + timeout

        def waiting() -> bool:
            match ready():
                case True:
                    return False
                case False if monotonic() >= deadline:
                    state = "" if describe is None else f": {describe()!r}"
                    pytest.fail(f"UI condition timed out after {timeout:.2f}s{state}", pytrace=False)
                case False:
                    return True

        yield from (interval for _ in iter(waiting, False))

    def area(self, space_type: str = "VIEW_3D", /) -> tuple[bpy.types.Area, bpy.types.Region]:
        """Returns the first area matching `space_type` and its `WINDOW` region on the active window."""
        area = next((candidate for candidate in self.window.screen.areas if candidate.type == space_type), None)
        if area is None:
            pytest.fail(f"Active screen holds no {space_type} area", pytrace=False)
        region = next((candidate for candidate in area.regions if candidate.type == "WINDOW"), None)
        if region is None:
            pytest.fail(f"{space_type} area holds no WINDOW region", pytrace=False)
        return area, region

    def wait_shader_compilation(self, /, *, timeout: float = 30.0, interval: float = 0.01) -> Generator[float]:
        """Pumps Blender's main loop until deferred EEVEE/viewport shader compilation finishes."""
        yield from self.until(lambda: not bpy.app.is_job_running("SHADER_COMPILATION"), timeout=timeout, interval=interval, describe=lambda: "SHADER_COMPILATION still active")


# --- [OPERATIONS] -----------------------------------------------------------------------


def active_window() -> bpy.types.Window:
    """Resolve the window from the current Blender context and its manager."""
    match bpy.context.window, bpy.context.window_manager:
        case bpy.types.Window() as window, _:
            return window
        case _, manager if manager is not None and manager.windows:
            return manager.windows[0]
        case _:
            raise RuntimeError("Blender has no live UI window")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["UiPump", "active_window"]
