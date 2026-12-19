"""Installed Darkroom catalog with its placed look, and the catalog's own preview scene as the compositor sampler."""

from collections.abc import Callable, Iterator, Mapping
from types import ModuleType, SimpleNamespace

import bpy
import pytest

from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.render.compositor.effects import CompositorEffect
from rasm.blender_host.plugin import preview_sampler, PreviewSampler
from rasm.testing import settled

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def darkroom(installed: Callable[[str], ModuleType], render: ModuleType, identity: Identity) -> SimpleNamespace:
    """Uses the installed extension's registration and vendored module identities."""
    catalog = installed("catalog")
    effects = installed("rasm.blender.render.compositor.effects")
    exposure_mod = installed("effects.grade.exposure")

    def place(scene: bpy.types.Scene, effect: CompositorEffect, /, *, values: Mapping[Key, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        entry = settled(catalog.chain.placed(identity, scene, effect, effects.Entry(record=settled(effect.seeded(scene)))))
        assert isinstance(entry, bpy.types.SceneCompositorEffect)
        match values:
            case None:
                pass
            case supplied:
                settled(effects.entered(identity, entry, supplied))
        return entry

    def graded(scene: bpy.types.Scene, /) -> tuple[bpy.types.SceneCompositorEffect, ...]:
        return (place(scene, catalog.exposure, values={exposure_mod.STOPS.key: 0.5}), place(scene, catalog.glare), place(scene, catalog.primary))

    return SimpleNamespace(
        identity=identity,
        render=render,
        effects=effects,
        execution=installed("rasm.blender.render.sessions.execution"),
        recipes=installed("rasm.blender.render.compositor.recipes"),
        stacks=installed("rasm.blender.render.compositor.stacks"),
        catalog=catalog,
        renders=installed("render.renders"),
        temporal=installed("render.temporal"),
        module=installed,
        place=place,
        graded=graded,
    )


@pytest.fixture
def sampler(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> Iterator[PreviewSampler]:
    """Samples through the preview scene the catalog's tiles render in, whose renders stage every entry, its runtime scenes released after the case."""
    with preview_sampler(darkroom.identity, camera_scene, render_module=darkroom.render, preview=darkroom.catalog.tiles.preview) as active:
        yield active
