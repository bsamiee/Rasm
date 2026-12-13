"""Installed Darkroom catalog with its placed look, and the catalog's own preview scene as the compositor sampler."""

from collections.abc import Iterator, Mapping
from functools import partial
from importlib import import_module
from types import ModuleType, SimpleNamespace

import bpy
import pytest

from rasm.blender.data import Identity, Key, Value
from rasm.blender.render import CompositorEffect
from rasm.blender_host.plugin import PreviewSampler
from rasm.testing import settled

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def darkroom(addon: ModuleType, identity: Identity) -> SimpleNamespace:
    """Uses the installed extension's registration and vendored module identities."""
    load = partial(import_module, package=addon.__name__)
    render, catalog = load(".rasm.blender.render"), load(".catalog")

    def place(scene: bpy.types.Scene, effect: CompositorEffect, /, *, values: Mapping[Key, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        entry = settled(catalog.chain.placed(identity, scene, effect, render.Entry(record=settled(effect.seeded(scene)))))
        assert isinstance(entry, bpy.types.SceneCompositorEffect)
        if values is not None:
            settled(render.entered(identity, entry, values))
        return entry

    def graded(scene: bpy.types.Scene, /) -> tuple[bpy.types.SceneCompositorEffect, ...]:
        return (place(scene, catalog.exposure, values={catalog.STOPS.key: 0.5}), place(scene, catalog.glare), place(scene, catalog.primary))

    return SimpleNamespace(
        identity=identity,
        render=render,
        catalog=catalog,
        records=load(".rasm.records"),
        rendering=load(".rasm.rendering"),
        renders=load(".render.renders"),
        temporal=load(".render.temporal"),
        place=place,
        graded=graded,
    )


@pytest.fixture
def sampler(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> Iterator[PreviewSampler]:
    """Samples through the preview scene the catalog's tiles render in, whose renders stage every entry, its runtime scenes released after the case."""
    preview = darkroom.catalog.tiles.preview
    try:
        yield PreviewSampler(identity=darkroom.identity, scene=camera_scene, preview=preview, render_module=darkroom.render)
    finally:
        bpy.data.batch_remove(ids=tuple(block for block, _ in preview.scene.held(darkroom.identity)))
