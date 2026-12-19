"""Darkroom registration lifecycle, effect ordering, stage borders, scale metadata, and exclusive slots in Blender."""

from pathlib import Path
import subprocess
import sys
import tomllib
from types import ModuleType

import bpy
from expression import Some
from expression.collections import seq
import numpy
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.render.compositor.catalog import OfferedEffects
from rasm.blender.render.compositor.effects import CompositorEffect
from rasm.blender_host.plugin import Installed
from rasm.blender_host.sampling import EffectPlacement
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.timeout(90)
def test_darkroom_unregister_and_reregister_cycle_restores_handlers_and_operators(
    installed: Installed, identity: Identity, offered: OfferedEffects, addon: ModuleType, pytestconfig: pytest.Config
) -> None:
    """Disabling the installed extension releases its callbacks and commands. Re-enabling restores effect placement."""
    archive = Path(addon.__file__ or "").resolve().parent
    vendored = tomllib.loads((archive / "vendored-imports.toml").read_text(encoding="utf-8"))
    assert {"rasm.blender", "rasm.imaging", "rasm.records", "rasm.rendering", "rasm.telemetry"} <= vendored.keys()

    workspace = pytestconfig.rootpath / "libs/python/blender/pyproject.toml"
    pins = dict(pin.lower().split("==", 1) for pin in tomllib.loads(workspace.read_text(encoding="utf-8"))["tool"]["uv"]["constraint-dependencies"])
    modules = {"numpy": numpy, "opencolorio": PyOpenColorIO, "openimageio": OpenImageIO}
    host_python = Path(sys.base_prefix).resolve()
    assert all(Path(module.__file__).resolve().is_relative_to(host_python) for module in modules.values())
    assert {name: module.__version__ for name, module in modules.items()} == {name: pins[name] for name in modules}

    exposure = installed("effects.grade.exposure").exposure
    script = f"""
import bpy

pkg = {addon.__name__!r}
operators = getattr(bpy.ops, {identity.manifest.id!r})
adding = {offered.adding.key!r}

def handlers():
    return {{name: tuple(value) for name in dir(bpy.app.handlers) if isinstance(value := getattr(bpy.app.handlers, name), list)}}

baseline = handlers()
assert adding not in dir(operators)
assert bpy.ops.preferences.addon_enable(module=pkg) == {{'FINISHED'}}
enabled = handlers()
assert enabled != baseline
assert adding in dir(operators)

assert bpy.ops.preferences.addon_disable(module=pkg) == {{'FINISHED'}}
assert handlers() == baseline
assert adding not in dir(operators)

assert bpy.ops.preferences.addon_enable(module=pkg) == {{'FINISHED'}}
assert {{name: len(value) for name, value in handlers().items()}} == {{name: len(value) for name, value in enabled.items()}}
assert adding in dir(operators)

scene = bpy.context.scene
before = {{entry.name for entry in scene.compositor_effects}}
assert getattr(operators, adding)(kind={exposure.kind!r}) == {{'FINISHED'}}
(added,) = (entry for entry in scene.compositor_effects if entry.name not in before)
assert added.name == {exposure.title!r} and added.node_group is not None
"""
    completed = subprocess.run(
        (bpy.app.binary_path, "--offline-mode", "--background", "--factory-startup", "-noaudio", "--python-exit-code", "1", "--python-expr", script), capture_output=True, text=True, timeout=60
    )
    assert completed.returncode == 0, completed.stdout + completed.stderr


def test_catalog_orders_effects_inserted_out_of_order(installed: Installed, identity: Identity, offered: OfferedEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """Effects placed out of order still process optics, grade, formation, then finish, and moving across the formation border is refused."""
    detail = installed("effects.optics.detail")
    dither = installed("effects.finish.dither").dither
    formation = installed("effects.formation.display").formation
    exposure = installed("effects.grade.exposure").exposure
    settled(installed("rasm.blender.data.rna.snapshots").assigned(camera_scene, {("render", "engine"): "CYCLES"}))
    top, border, grade, base = (place_effect(camera_scene, effect) for effect in (dither, formation, exposure, detail.spatial_denoise))
    expected = (base, grade, border, top)
    assert tuple(entry for entry in camera_scene.compositor_effects if entry in expected) == expected
    refused(offered.moved(identity, camera_scene, border.name, Some(installed("rasm.blender.render.compositor.entries").Toward.UP)), installed("rasm.records.faults").Reason.OUTSIDE)


def test_catalog_rivals_enforce_exclusivity_for_tones_and_singleton_slots(
    installed: Installed, identity: Identity, offered: OfferedEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene
) -> None:
    """Duplicate exclusive effects and rival tone mappers reuse a slot. Exposure effects stack independently."""
    display = installed("effects.formation.display")

    def verify_singleton(effect: CompositorEffect) -> None:
        first = place_effect(camera_scene, effect)
        assert place_effect(camera_scene, effect) == first, effect.kind
        assert tuple(effect.entries(identity, camera_scene)) == (first,), effect.kind

    seq.iter(verify_singleton)((installed("effects.grade.luts").cdl, display.formation, display.peak_mapping, installed("effects.finish.dither").dither))

    exposure = installed("effects.grade.exposure").exposure
    first_exp = place_effect(camera_scene, exposure)
    second_exp = place_effect(camera_scene, exposure)
    assert first_exp != second_exp
    assert tuple(exposure.entries(identity, camera_scene)) == (first_exp, second_exp)

    neutral = installed("effects.formation.tone").neutral
    kept = place_effect(camera_scene, neutral)

    def verify_rival(effect: CompositorEffect) -> None:
        returned = settled(offered.placed(identity, camera_scene, effect, installed("rasm.blender.render.compositor.effects").Entry(effect.record())))
        assert returned == kept, effect.kind
        assert next(effect.entries(identity, camera_scene), None) is None, effect.kind

    seq.iter(verify_rival)(effect for effect in installed("catalog").tones if effect is not neutral)
