"""Panels, shortcuts and gizmos of an extension, as Blender draws them and takes input for them."""

from collections.abc import Callable
import logging
import sys
from typing import override, TYPE_CHECKING

import bpy
from expression import Ok, Option, Some
import mathutils
import pytest

from rasm.addons.addon import Addon
from rasm.addons.gizmos import Drag, Gizmo, GizmoGroup, GizmoShape, TargetHandler
from rasm.addons.keymaps import Chord, Keymap, MouseButton
from rasm.addons.layout.items import Label
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.lifecycle.logs import Log
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Registration
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import Extension
from rasm.blender_host.windows import drawn_texts, Window
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.faults import Fault, Outcome
from rasm.testing.outcomes import settled

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Point = tuple[float, float]

# --- [OPERATIONS] -----------------------------------------------------------------------


def _square(moved: Callable[[float], Outcome[None]], /) -> Gizmo[Point]:
    """Builds a gizmo that handles its own drag."""

    def began(_addon: Addon, _context: bpy.types.Context, _gizmo: bpy.types.Gizmo) -> Outcome[Option[Drag]]:
        return Ok(Some(Drag(move=lambda travel: moved(travel.dx), cancel=lambda: moved(0.0))))

    corners = ((-20.0, -20.0), (20.0, -20.0), (20.0, 20.0), (-20.0, -20.0), (20.0, 20.0), (-20.0, 20.0))
    return Gizmo(kind=GizmoShape(key="square", primitive="TRIS", vertices=corners, drag=began), matrix=lambda center: Ok(Some(mathutils.Matrix.Translation((*center, 0.0)))))


def _ring(moved: Callable[[float], Outcome[None]], /) -> Gizmo[Point]:
    """Builds one of Blender's gizmos over a computed value."""

    def write(_center: Point, offset: tuple[float, ...]) -> Outcome[None]:
        return moved(offset[0])

    return Gizmo.point(TargetHandler[Point, tuple[float, ...]](get=lambda _center: (0.0, 0.0, 0.0), set=write), size=20.0, origin=lambda center: center)


# --- [FIXTURES] -------------------------------------------------------------------------


class _Quiet(Log):
    """Log of a case that provokes refusals, kept out of the file its scene is judged by."""

    @override
    def record(self, faults: tuple[Fault, ...], /, *, level: int = logging.ERROR) -> None:
        """Drops the faults."""


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_panel_shows_why_an_item_fails_and_draws_the_others(extension: Extension, window: Window) -> None:
    """An item that raises and a property Blender lacks say so where they stand, and neither stops the extension from registering."""
    drawn: list[tuple[str, ...]] = []

    def offline(_layout: bpy.types.UILayout, _context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        raise RuntimeError("the light meter is offline")

    def read(layout: bpy.types.UILayout, _context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        drawn.append(drawn_texts(layout))

    sidebar = EditorRegion(space="VIEW_3D", category="Probe")
    meter = Panel(key="meter", at=(sidebar,), items=(offline, Property(DataPath(bpy.types.Scene, "absent_exposure")), Label("Exposure"), read))
    with Registration(extension.package, (meter,), log=_Quiet).opened() as enabled:
        settled(enabled)
        window.sidebar(sidebar.category)
        window.until(lambda: bool(drawn))

    raised, absent, label = drawn[-1]
    assert "the light meter is offline" in raised
    assert "absent_exposure" in absent
    assert label == "Exposure"


@pytest.mark.usefixtures("window")
def test_viewport_keymap_installs_native_shortcuts_and_releases_them(extension: Extension) -> None:
    """A shortcut with Ctrl also takes Command on a Mac, and the button that selects is the left one, clicked, as Blender is installed. Both go with the extension."""

    @Operator.of()
    def select_probe(_call: Call) -> None:
        """Finishes without a change."""

    manager = bpy.context.window_manager
    assert manager is not None
    assert manager.keyconfigs.addon is not None
    viewport = Keymap("3D View", ((Chord(type="K", ctrl=1), select_probe), (Chord(type=MouseButton.SELECT), select_probe)))
    with Registration(extension.package, (viewport,), log=Telemetry).opened() as enabled:
        operator = f"{settled(enabled).manifest.id}.{select_probe.key}"
        keymap = manager.keyconfigs.addon.keymaps.find("3D View", space_type="VIEW_3D", region_type="WINDOW")
        assert keymap is not None
        assigned = sorted((item.type, item.value, item.ctrl, item.oskey) for item in keymap.keymap_items if item.idname == operator)
        assert assigned == [*((("K", "PRESS", 0, 1),) if sys.platform == "darwin" else ()), ("K", "PRESS", 1, 0), ("LEFTMOUSE", "CLICK", 0, 0)]

    assert not any(item.idname == operator for item in keymap.keymap_items)


@pytest.mark.parametrize("build", [_square, _ring])
def test_undo_during_a_gizmo_drag_keeps_what_it_brought_back(build: Callable[[Callable[[float], Outcome[None]]], Gizmo[Point]], registered: Registered, window: Window, scene: bpy.types.Scene) -> None:
    """The rest of a drag writes nothing over the data an undo restored, whether Blender or the extension handles the drag."""
    handle = bpy.data.objects.new("Handle", None)
    scene.collection.objects.link(handle)
    name = handle.name
    assert bpy.ops.ed.undo_push(message="Linked") == {"FINISHED"}
    bpy.data.objects[name].location.y = 5.0
    assert bpy.ops.ed.undo_push(message="Placed") == {"FINISHED"}
    area, region = window.area()
    center = region.width // 2, region.height // 2
    travel = window.drag_threshold + 13
    moves: list[float] = []

    def moved(distance: float) -> Outcome[None]:
        moves.append(distance)
        bpy.data.objects[name].location.x = distance
        return Ok(None)

    def point(dx: int, kind: "rna_enums.EventTypeItems" = "MOUSEMOVE", value: "rna_enums.EventValueItems" = "NOTHING") -> None:
        window.send(kind, value, dx=dx)
        window.step()

    registered((GizmoGroup(key="mover", space="VIEW_3D", gizmos=(build(moved),), read=lambda _addon, _context: Ok(Some((float(center[0]), float(center[1]))))),))
    region.tag_redraw()
    point(1)
    point(0)
    point(0, "LEFTMOUSE", "PRESS")
    point(travel)
    point(travel + 24)
    window.until(lambda: bool(moves), describe=lambda: list(window.native.modal_operators))
    assert bpy.data.objects[name].location.x != 0.0

    with bpy.context.temp_override(window=window.native, area=area, region=region):
        assert bpy.ops.ed.undo() == {"FINISHED"}
    moves.clear()
    point(travel + 48)
    point(travel + 48, "LEFTMOUSE", "RELEASE")
    window.until(lambda: not window.native.modal_operators, describe=lambda: list(window.native.modal_operators))
    assert not moves
    assert bpy.data.objects[name].location.to_tuple() == (0.0, 0.0, 0.0)
