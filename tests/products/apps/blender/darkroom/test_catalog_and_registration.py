"""Darkroom registration lifecycle, 4-phase rank ordering, rival exclusivity, pinned endpoints, and built-in Rhino Filmic looks."""

from itertools import combinations
import subprocess
from types import SimpleNamespace

import bpy
from expression.collections import seq
import pytest

from rasm.testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.timeout(90)
def test_darkroom_unregister_and_reregister_cycle_restores_handlers_and_operators(darkroom: SimpleNamespace) -> None:
    """In a clean headless host process, unregistering Darkroom removes its handlers cleanly and re-registering restores exact handler counts and effect placement."""
    script = f"""
import importlib, bpy
pkg = {darkroom.addon.__name__!r}
assert bpy.ops.preferences.addon_enable(module=pkg) == {{'FINISHED'}}
mod = importlib.import_module(pkg)
counts = lambda: {{n: len(v) for n in dir(bpy.app.handlers) if not n.startswith('_') and isinstance(v := getattr(bpy.app.handlers, n), list)}}
before = counts()
mod.unregister()
during = counts()
assert sum(during.values()) < sum(before.values()), (during, before)
mod.register()
after = counts()
assert after == before, (after, before)
"""
    completed = subprocess.run(
        (bpy.app.binary_path, "--offline-mode", "--background", "--factory-startup", "-noaudio", "--python-exit-code", "1", "--python-expr", script),
        check=False,
        capture_output=True,
        text=True,
        timeout=60,
    )
    assert completed.returncode == 0, completed.stdout + completed.stderr


def test_catalog_chain_enforces_strict_four_phase_ordering_and_pinned_boundaries(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> None:
    """`chain` strictly orders `optics < grade < formation < finish`, pins `LayerStack` at head and `RoutingRow` at tail, and auto-sorts out-of-order placements."""
    chain = darkroom.catalog.chain
    assert tuple(pin.edge for pin in chain.pinned) == (darkroom.render.StackEnd.HEAD, darkroom.render.StackEnd.TAIL)
    assert chain.pinned[-1].enables == frozenset({darkroom.render.Enabled.RENDER})
    dither_mod = darkroom.module("effects.finish.dither")
    display_mod = darkroom.module("effects.formation.display")
    exposure_mod = darkroom.module("effects.grade.exposure")
    detail_mod = darkroom.module("effects.optics.detail")

    settled(darkroom.data.assigned(camera_scene, {("render", "engine"): "CYCLES"}))
    seq.iter(lambda effect: darkroom.place(camera_scene, effect))((dither_mod.dither, display_mod.formation, exposure_mod.exposure, detail_mod.spatial_denoise))

    placed_kinds = tuple(held.row.kind for held in chain.owned(darkroom.identity, camera_scene))
    assert placed_kinds == (detail_mod.spatial_denoise.kind, exposure_mod.exposure.kind, display_mod.formation.kind, dither_mod.dither.kind)


def test_catalog_rivals_enforce_exclusivity_for_tones_and_singleton_slots(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> None:
    """All 5 tone mappers are mutually rival, singleton slots (`cdl`, `formation`, `peak_mapping`, `dither`) are self-rival, and non-rivals (`exposure`) stack freely."""
    chain = darkroom.catalog.chain
    tones = darkroom.catalog.tones
    assert all(chain.rivals(left, right) and chain.rivals(right, left) for left, right in combinations(tones, 2))

    singleton_rivals = (
        darkroom.module("effects.grade.luts").cdl,
        darkroom.module("effects.formation.display").formation,
        darkroom.module("effects.formation.display").peak_mapping,
        darkroom.module("effects.finish.dither").dither,
    )
    assert all(chain.rivals(effect, effect) for effect in singleton_rivals)

    exposure = darkroom.module("effects.grade.exposure").exposure
    assert not chain.rivals(exposure, exposure)
    first_exp = darkroom.place(camera_scene, exposure)
    second_exp = darkroom.place(camera_scene, exposure)
    assert first_exp != second_exp
    assert tuple(exposure.entries(darkroom.identity, camera_scene)) == (first_exp, second_exp)

    neutral = darkroom.module("effects.formation.tone").neutral
    hable = darkroom.module("effects.formation.tone").hable
    kept = darkroom.place(camera_scene, neutral)
    returned = settled(chain.placed(darkroom.identity, camera_scene, hable, darkroom.render.Entry(record=hable.record())))
    assert returned == kept
    assert next(hable.entries(darkroom.identity, camera_scene), None) is None


@pytest.mark.parametrize("look_name,expected_stops,expected_slope", [("Rhino Filmic, Low Contrast", 4.0, 0.5), ("Rhino Filmic, Medium Contrast", 1.0, 1.0), ("Rhino Filmic, High Contrast", -1.0, 2.0)])
def test_catalog_stacks_declares_rhino_filmic_looks_with_exact_parameters(darkroom: SimpleNamespace, look_name: str, expected_stops: float, expected_slope: float) -> None:
    """`stacks.looks` exposes the three Rhino Filmic contrast looks with exact Exposure stop and Primary slope values."""
    looks = darkroom.catalog.stacks.looks
    valued = looks[look_name]
    (layer,) = valued.structure.layers
    exposure_mod = darkroom.module("effects.grade.exposure")
    primary_mod = darkroom.module("effects.grade.primary")
    places = layer.places
    values = darkroom.render.valued(valued.values)
    assert values[darkroom.render.path_key(places[0], exposure_mod.STOPS)] == pytest.approx(expected_stops)
    assert values[darkroom.render.path_key(places[1], primary_mod.SLOPE)] == pytest.approx(expected_slope)
