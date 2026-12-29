"""Redraw the sidebar of an extension beside a scene of ten thousand objects."""

from collections.abc import Iterable

import bpy
from expression import Ok

from rasm.addons.addon import Addon
from rasm.addons.layout.forms import properties
from rasm.addons.layout.items import Layout
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.lists import UIList
from rasm.addons.panels import EditorRegion, Panel
from rasm.blender_host.addons import Registered
from rasm.blender_host.windows import drawn_texts, Window
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.faults import Outcome
from rasm.testing.bench import BenchmarkFixture, digest_bytes

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_sidebar_redrawn(benchmark: BenchmarkFixture, registered: Registered, window: Window, scene: bpy.types.Scene) -> None:
    """Time one redraw of thirty open panels and a filtered, sorted list, as playback asks for at each frame."""
    for number in range(10_000):
        scene.collection.objects.link(bpy.data.objects.new(f"Part {number:05}", None))
    drawn: list[tuple[str, ...]] = []

    def tenth(_addon: Addon, _context: bpy.types.Context, _ui: bpy.types.UIList, items: bpy.types.bpy_prop_collection[bpy.types.Object]) -> Outcome[Iterable[bool]]:
        return Ok(number % 10 == 0 for number in range(len(items)))

    def read(layout: bpy.types.UILayout, _context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        drawn.append(drawn_texts(layout))

    def redraw() -> None:
        sidebar.tag_redraw()
        window.step()

    place = EditorRegion(space="VIEW_3D", category="Probe")
    settings = properties(bpy.types.Scene, *(f"render.{name}" for name in ("resolution_x", "resolution_y", "resolution_percentage", "film_transparent", "fps", "use_compositing")))
    parts = UIList[bpy.types.Object](key="parts", collection=DataPath(bpy.types.Scene, "objects"), cells=(Property(DataPath(bpy.types.Object, "hide_render"), text=""),), where=tenth, sort_by="name")
    panels = tuple(Panel(key=f"settings_{number}", at=(place,), items=(*settings[:4], Layout.row(*settings[4:]))) for number in range(30))
    registered((Panel(key="parts", at=(place,), items=(parts,)), *panels, Panel(key="last", at=(place,), items=(*settings, read))))
    sidebar = window.sidebar(place.category)
    window.until(lambda: bool(drawn))
    drawn.clear()

    rounds, warmup = 60, 4
    benchmark.pedantic(redraw, rounds=rounds, warmup_rounds=warmup)
    assert len(drawn) == rounds + warmup
    benchmark.extra_info["digest"] = digest_bytes(repr(drawn[-1]).encode())
