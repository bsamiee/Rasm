"""Pointer travel and Blender event bindings for modal commands."""

from collections.abc import Iterator
from enum import Enum
from typing import TYPE_CHECKING

import bpy
from expression import option
import msgspec

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

MODIFIERS = tuple((key, key.lower()) for key in ("SHIFT", "CTRL", "ALT", "OSKEY", "HYPER"))

# --- [TYPES] ----------------------------------------------------------------------------


class Gesture(Enum):
    """Pointer movement with the modal cursor and native grab flags."""

    DRAG = ("SCROLL_XY", "GRAB_CURSOR")
    DRAG_X = ("SCROLL_X", "GRAB_CURSOR_X")
    DRAG_Y = ("SCROLL_Y", "GRAB_CURSOR_Y")
    TRACK = ("CROSSHAIR", None)
    TIMED = (None, None)

    def __init__(self, cursor: "rna_enums.WindowCursorItems | None", grab: "rna_enums.OperatorTypeFlagItems | None") -> None:
        """Keeps the cursor and the native flags needed for a grabbed gesture."""
        self.cursor = cursor
        self.flags: frozenset[rna_enums.OperatorTypeFlagItems] = frozenset() if grab is None else frozenset(("BLOCKING", grab))


class Travel(msgspec.Struct, frozen=True, kw_only=True):
    """Region position, movement from press, and native tablet input."""

    x: int
    y: int
    dx: int
    dy: int
    dragged: bool
    precise: bool
    snapped: bool
    pressure: float
    tilt: tuple[float, float]
    type: "rna_enums.EventTypeItems"
    value: "rna_enums.EventValueItems"


class Press(msgspec.Struct, frozen=True, kw_only=True):
    """Press origin and device threshold in window pixels."""

    x: int
    y: int
    threshold: int

    @classmethod
    def at(cls, event: bpy.types.Event, /, *, threshold: int = 0) -> "Press":
        """Captures the press position before Blender recognized a drag."""
        x, y = (event.mouse_prev_press_x, event.mouse_prev_press_y) if event.value == "CLICK_DRAG" else (event.mouse_x, event.mouse_y)
        return cls(x=x, y=y, threshold=threshold)

    def travel(self, event: bpy.types.Event, *, snapped: bool, precise: bool) -> Travel:
        """Measures the event from the press origin."""
        dx, dy = event.mouse_x - self.x, event.mouse_y - self.y
        return Travel(
            x=event.mouse_region_x,
            y=event.mouse_region_y,
            dx=dx,
            dy=dy,
            dragged=event.value == "CLICK_DRAG" or max(abs(dx), abs(dy)) > self.threshold,
            precise=precise,
            snapped=snapped,
            pressure=event.pressure,
            tilt=(event.tilt[0], event.tilt[1]),
            type=event.type,
            value=event.value,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def active_items(context: bpy.types.Context, name: str, /) -> Iterator[bpy.types.KeyMapItem]:
    """Read enabled bindings from the user keymap including overrides."""
    active = option.of_optional(context.window_manager).bind(lambda manager: option.of_optional(manager.keyconfigs.user))
    return (item for user in active.to_list() if (keymap := user.keymaps.get(name)) is not None for item in keymap.active().keymap_items if item.active)


def precision_keys(context: bpy.types.Context, /) -> Iterator[bpy.types.KeyMapItem]:
    """Find bindings for precise transforms in the active modal keymap."""
    return (item for item in active_items(context, "Transform Modal Map") if str(item.propvalue) == "PRECISION")


def precise(context: bpy.types.Context, event: bpy.types.Event, pressed: frozenset["rna_enums.EventTypeItems"], /) -> bool:
    """Check whether a precision binding is held for this event."""
    return any(item.type in pressed or any(item.type.removeprefix("LEFT_").removeprefix("RIGHT_") == key and getattr(event, member) for key, member in MODIFIERS) for item in precision_keys(context))


def pressed_keys(events: frozenset["rna_enums.EventTypeItems"], event: bpy.types.Event, /) -> frozenset["rna_enums.EventTypeItems"]:
    """Track pressed keys across press, drag and release events."""
    match event.value:
        case "PRESS" | "CLICK_DRAG":
            return events | {event.type}
        case "RELEASE":
            return events - {event.type}
        case _:
            return events


def matches_event(item: bpy.types.KeyMapItem, event: bpy.types.Event, pressed: frozenset["rna_enums.EventTypeItems"], /) -> bool:
    """Match the event and held modifiers against a keymap binding."""
    modifier = event.type.removeprefix("LEFT_").removeprefix("RIGHT_")
    return (
        item.type in {"ANY", event.type}
        and item.value in {"ANY", event.value}
        and (item.repeat or not event.is_repeat)
        and (event.value != "CLICK_DRAG" or item.direction in {"ANY", event.direction})
        and (item.key_modifier == "NONE" or item.key_modifier in pressed)
        and (item.any or all(modifier == key or getattr(item, member) in {-1, getattr(event, member)} for key, member in MODIFIERS))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Gesture", "Press", "Travel", "active_items", "matches_event", "precise"]
