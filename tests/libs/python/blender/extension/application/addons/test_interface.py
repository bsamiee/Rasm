"""Panels, lists, shortcuts and gizmos of an extension, as Blender's window draws them and takes input for them."""

from collections.abc import Callable, Iterable
import logging
from typing import override, TYPE_CHECKING

import bpy
from expression import Ok, Option, Some
import mathutils
import pytest

from rasm.addons.addon import Addon
from rasm.addons.gizmos import Drag, Gizmo, GizmoGroup, GizmoShape, TargetHandler
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.layout.items import Label
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.lifecycle.logs import Log
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.lists import UIList
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Registration
from rasm.blender_host.plugin import BlendFile, Extension
from rasm.blender_host.windows import drawn_texts, Window
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.faults import Fault, Outcome
from rasm.testing.outcomes import settled

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

SIDEBAR = EditorRegion(space="VIEW_3D", category="Probe")

# --- [TYPES] ----------------------------------------------------------------------------

type Point = tuple[float, float]


class _Quiet(Log):
    """Log of a case that provokes refusals, kept out of the file its scene is judged by."""

    @override
    def record(self, faults: tuple[Fault, ...], /, *, level: int = logging.ERROR) -> None:
        """Drops the faults."""


# --- [FIXTURES] -------------------------------------------------------------------------


def _place(scene: bpy.types.Scene, name: str, data: bpy.types.ID | None = None, /) -> bpy.types.Object:
    placed = bpy.data.objects.new(name, data)
    scene.collection.objects.link(placed)
    return placed


def _square(moved: Callable[[float], Outcome[None]], /) -> Gizmo[Point]:
    """Builds a gizmo that handles its own drag."""

    def began(_addon: Addon, _gizmo: bpy.types.Gizmo, _context: bpy.types.Context) -> Outcome[Option[Drag]]:
        return Ok(Some(Drag(move=lambda travel: moved(travel.dx), cancel=lambda: moved(0.0))))

    corners = ((-20.0, -20.0), (20.0, -20.0), (20.0, 20.0), (-20.0, -20.0), (20.0, 20.0), (-20.0, 20.0))
    return Gizmo(kind=GizmoShape(key="square", primitive="TRIS", vertices=corners, drag=began), matrix=lambda center: Ok(Some(mathutils.Matrix.Translation((*center, 0.0)))))


def _ring(moved: Callable[[float], Outcome[None]], /) -> Gizmo[Point]:
    """Builds one of Blender's gizmos over a computed value."""

    def write(_center: Point, offset: tuple[float, ...]) -> Outcome[None]:
        return moved(offset[0])

    return Gizmo.point(TargetHandler[Point, tuple[float, ...]](get=lambda _center: (0.0, 0.0, 0.0), set=write), size=20.0, origin=lambda center: center)


# --- [TESTS] ----------------------------------------------------------------------------

# --- [PANELS]


def test_a_panel_shows_why_an_item_fails_and_draws_the_others(extension: Extension, window: Window) -> None:
    """An item that raises and a property Blender lacks say so where they stand, and neither stops the extension from registering."""
    drawn: list[tuple[str, ...]] = []

    def offline(_layout: bpy.types.UILayout, _context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        raise RuntimeError("the light meter is offline")

    def read(layout: bpy.types.UILayout, _context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        drawn.append(drawn_texts(layout))

    meter = Panel(key="meter", at=(SIDEBAR,), items=(offline, Property(DataPath(bpy.types.Scene, "absent_exposure")), Label("Exposure"), read))
    with Registration(extension.package, (meter,), log=_Quiet).opened() as enabled:
        settled(enabled)
        window.sidebar(SIDEBAR.category)
        window.until(lambda: bool(drawn))

    raised, absent, label = drawn[-1]
    assert "the light meter is offline" in raised
    assert "absent_exposure" in absent
    assert label == "Exposure"


def test_a_panel_draws_in_tabs_named_in_any_script(extension: Extension, window: Window) -> None:
    """One panel placed in an English, a Japanese and a Persian tab registers a class for each."""
    tabs = (SIDEBAR.category, "道具", "ابزار")
    drawn: set[str] = set()

    def seen(_layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        assert context.region is not None
        drawn.add(context.region.active_panel_category)

    tools = Panel(key="tools", at=tuple(EditorRegion(space=SIDEBAR.space, category=tab) for tab in tabs), items=(seen,))
    with Registration(extension.package, (tools,), log=Telemetry).opened() as enabled:
        settled(enabled)
        for tab in tabs:
            window.sidebar(tab)
            window.until(lambda tab=tab: tab in drawn, describe=lambda: drawn)


def test_a_shortcut_opens_a_panel_that_has_no_place(extension: Extension, window: Window) -> None:
    """A shortcut registers the panel it names, which then opens at the pointer."""
    drawn: list[bool] = []

    def seen(_layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        drawn.append(context.region_popup is not None)

    quick = Panel(key="quick", items=(Label("Quick"), seen))
    _, region = window.area()

    def press(key: "rna_enums.EventTypeItems", value: "rna_enums.EventValueItems") -> None:
        window.native.event_simulate(type=key, value=value, x=region.x + region.width // 2, y=region.y + region.height // 2)
        window.step()

    with Registration(extension.package, (Keymap("3D View", ((Chord(type="F19"), quick),)),), log=Telemetry).opened() as enabled:
        settled(enabled)
        press("MOUSEMOVE", "NOTHING")
        press("F19", "PRESS")
        press("F19", "RELEASE")
        window.until(lambda: bool(drawn))
        press("ESC", "PRESS")
        press("ESC", "RELEASE")
    assert all(drawn)


# --- [LISTS]


def test_a_list_asks_its_filter_once_a_redraw(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """A filter answers for the whole collection at once, and the rows it leaves follow the property they are sorted by."""
    for name, data in (("Key", bpy.data.lights.new("Key", "AREA")), ("Table", None), ("Fill", bpy.data.lights.new("Fill", "AREA"))):
        _place(scene, name, data)
    filtered: list[int] = []
    rows: list[str] = []
    redrawn: list[tuple[str, ...]] = []

    def lights(_addon: Addon, _context: bpy.types.Context, _ui: bpy.types.UIList, items: bpy.types.bpy_prop_collection[bpy.types.Object]) -> Outcome[Iterable[bool]]:
        filtered.append(len(items))
        return Ok([item.type == "LIGHT" for item in items])

    def row(_layout: bpy.types.UILayout, _context: bpy.types.Context, data: BpyStruct, _addon: Addon) -> None:
        assert isinstance(data, bpy.types.Object)
        rows.append(data.name)

    def ended(_layout: bpy.types.UILayout, _context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        redrawn.append(tuple(rows))
        rows.clear()

    listed = UIList[bpy.types.Object](key="lights", collection=DataPath(bpy.types.Scene, "objects"), cells=(row,), where=lights, sort_by="name")
    with Registration(extension.package, (Panel(key="lights", at=(SIDEBAR,), items=(listed, ended)),), log=Telemetry).opened() as enabled:
        settled(enabled)
        window.sidebar(SIDEBAR.category)
        window.until(lambda: bool(redrawn))
        assert filtered == [3] * len(redrawn)
        assert redrawn[-1] == ("Fill", "Key")


def test_a_list_keeps_its_selection_when_the_file_opens_again(extension: Extension, window: Window, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """The region holds the selection of a list that has no index property, for the panel reading it and for the next session."""
    for name in ("First", "Second", "Third"):
        _place(scene, name)
    lists: set[tuple[str, str]] = set()
    picked: list[str] = []

    def every(_addon: Addon, _context: bpy.types.Context, ui: bpy.types.UIList, items: bpy.types.bpy_prop_collection[bpy.types.Object]) -> Outcome[Iterable[bool]]:
        lists.add((ui.bl_idname, ui.list_id))
        return Ok([True] * len(items))

    def detail(_layout: bpy.types.UILayout, _context: bpy.types.Context, data: BpyStruct, _addon: Addon) -> None:
        assert isinstance(data, bpy.types.Object)
        picked.append(data.name)

    objects = UIList[bpy.types.Object](key="objects", collection=DataPath(bpy.types.Scene, "objects"), where=every)
    panels = (Panel(key="objects", at=(SIDEBAR,), items=(objects,)), Panel(key="details", at=(SIDEBAR,), items=(detail,), data=objects.selected))
    with Registration(extension.package, panels, log=Telemetry).opened() as enabled:
        settled(enabled)
        sidebar = window.sidebar(SIDEBAR.category)
        window.until(lambda: bool(lists))
        ((name, listed),) = lists
        sidebar.active_item_index_set(name, listed, 1)
        window.until(lambda: picked[-1:] == ["Second"], describe=lambda: picked)

        blend_file.reload()
        window.step()
        picked.clear()
        window.sidebar(SIDEBAR.category)
        window.until(lambda: bool(picked))
        assert set(picked) == {"Second"}


# --- [GIZMOS]


@pytest.mark.parametrize("build", [_square, _ring])
def test_undo_during_a_gizmo_drag_keeps_what_it_brought_back(build: Callable[[Callable[[float], Outcome[None]]], Gizmo[Point]], extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """The rest of a drag writes nothing over the data an undo restored, whether Blender or the extension handles the drag."""
    name = _place(scene, "Handle").name
    assert bpy.ops.ed.undo_push(message="Linked") == {"FINISHED"}
    bpy.data.objects[name].location.y = 5.0
    assert bpy.ops.ed.undo_push(message="Placed") == {"FINISHED"}
    area, region = window.area()
    center = region.width // 2, region.height // 2
    preferences = bpy.context.preferences
    assert preferences is not None
    travel = int(preferences.inputs.drag_threshold * preferences.system.ui_scale) + 13
    moves: list[float] = []

    def moved(distance: float) -> Outcome[None]:
        moves.append(distance)
        bpy.data.objects[name].location.x = distance
        return Ok(None)

    def point(dx: int, kind: "rna_enums.EventTypeItems" = "MOUSEMOVE", value: "rna_enums.EventValueItems" = "NOTHING") -> None:
        window.native.event_simulate(type=kind, value=value, x=region.x + center[0] + dx, y=region.y + center[1])
        window.step()

    group = GizmoGroup(key="mover", space="VIEW_3D", gizmos=(build(moved),), read=lambda _addon, _context: Ok(Some((float(center[0]), float(center[1])))))
    with Registration(extension.package, (group,), log=Telemetry).opened() as enabled:
        settled(enabled)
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
