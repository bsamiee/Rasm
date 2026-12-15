"""Installed Darkroom catalog with its placed look, and the catalog's own preview scene as the compositor sampler."""

from collections.abc import Callable, Iterator, Mapping
from types import ModuleType, SimpleNamespace

import bpy
import pytest

from rasm.blender.data import Identity, Key, Value
from rasm.blender.render import CompositorEffect
from rasm.blender_host.plugin import preview_sampler, PreviewSampler
from rasm.testing import settled

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def darkroom(installed: Callable[[str], ModuleType], render: ModuleType, identity: Identity) -> SimpleNamespace:
    """Uses the installed extension's registration and vendored module identities."""
    catalog = installed("catalog")

    def place(scene: bpy.types.Scene, effect: CompositorEffect, /, *, values: Mapping[Key, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        entry = settled(catalog.chain.placed(identity, scene, effect, render.Entry(record=settled(effect.seeded(scene)))))
        assert isinstance(entry, bpy.types.SceneCompositorEffect)
        match values:
            case None:
                pass
            case supplied:
                settled(render.entered(identity, entry, supplied))
        return entry

    def graded(scene: bpy.types.Scene, /) -> tuple[bpy.types.SceneCompositorEffect, ...]:
        return (place(scene, catalog.exposure, values={catalog.STOPS.key: 0.5}), place(scene, catalog.glare), place(scene, catalog.primary))

    return SimpleNamespace(identity=identity, render=render, catalog=catalog, renders=installed("render.renders"), temporal=installed("render.temporal"), place=place, graded=graded)


@pytest.fixture
def sampler(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> Iterator[PreviewSampler]:
    """Samples through the preview scene the catalog's tiles render in, whose renders stage every entry, its runtime scenes released after the case."""
    with preview_sampler(darkroom.identity, camera_scene, render_module=darkroom.render, preview=darkroom.catalog.tiles.preview) as active:
        yield active
