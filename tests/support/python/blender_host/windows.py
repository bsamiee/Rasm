"""Blender's window, whose event loop runs while a case waits."""

from collections.abc import Callable
from time import monotonic
from typing import TYPE_CHECKING

import bpy
from greenlet import getcurrent
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender_host.scenes import assign

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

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
        shown = next(((area, region) for area in self.native.screen.areas if area.type == space_type for region in area.regions if region.type == "WINDOW"), None)
        assert shown is not None, f"The window shows no {space_type}"
        return shown

    def sidebar(self, tab: str, space_type: str = "VIEW_3D", /) -> bpy.types.Region:
        """Open a tab in the sidebar of the first editor of a type, which knows its tabs once it is drawn."""
        area, _ = self.area(space_type)
        space = area.spaces.active
        assert isinstance(space, bpy.types.SpaceView3D | bpy.types.SpaceImageEditor | bpy.types.SpaceNodeEditor | bpy.types.SpaceSequenceEditor)
        space.show_region_ui = True
        (region,) = (region for region in area.regions if region.type == "UI")
        region.tag_redraw()
        self.step()
        assign(region, active_panel_category=tab)
        region.tag_redraw()
        return region

    def pixels(self, space_type: str = "VIEW_3D", /) -> NDArray[numpy.float32]:
        """Draw the first editor of a type anew, and return what its content region shows as `(height, width, 4)` from 0 to 1, top row first."""
        _, region = self.area(space_type)
        region.tag_redraw()
        self.step()
        shown: object = self.native.screenshot(region=((region.x, region.y), (region.x + region.width, region.y + region.height)))
        assert isinstance(shown, memoryview)
        return numpy.asarray(shown, dtype=numpy.float32)[::-1] / 255.0

    @property
    def drag_threshold(self) -> int:
        """Pixels the pointer travels before Blender takes a press for a drag."""
        preferences = bpy.context.preferences
        assert preferences is not None
        return int(preferences.inputs.drag_threshold * preferences.system.ui_scale)

    def send(self, kind: "rna_enums.EventTypeItems", value: "rna_enums.EventValueItems" = "NOTHING", /, *, dx: int = 0, dy: int = 0) -> None:
        """Send a key or pointer event to the middle of the first 3D View, or `dx` pixels to the right of it and `dy` above."""
        _, region = self.area()
        self.native.event_simulate(type=kind, value=value, x=region.x + region.width // 2 + dx, y=region.y + region.height // 2 + dy)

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


class _Drawn(msgspec.Struct, frozen=True, kw_only=True):
    """Layout or control as `UILayout.introspect` describes it."""

    draw_string: str = ""
    items: "tuple[_Drawn, ...]" = ()

    @property
    def texts(self) -> tuple[str, ...]:
        """Its own text and those of the items in it."""
        return (*filter(None, (self.draw_string,)), *(text for item in self.items for text in item.texts))


# --- [OPERATIONS] -----------------------------------------------------------------------


def drawn_texts(layout: bpy.types.UILayout, /) -> tuple[str, ...]:
    """Return the texts a layout holds so far, in the order they are drawn."""
    return tuple(text for item in msgspec.convert(layout.introspect(), tuple[_Drawn, ...]) for text in item.texts)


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

__all__ = ["Window", "drawn_texts"]
