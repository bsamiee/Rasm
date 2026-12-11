"""Installed Darkroom catalog and vendored compositor sampler."""

from collections.abc import Iterator, Mapping
from functools import partial
from importlib import import_module
from types import ModuleType, SimpleNamespace

import bpy
import pytest

from rasm.blender_host.plugin import preview_sampler, PreviewSampler
from rasm.testing import settled
from rasm_extension.data import Identity, Key, Value
from rasm_extension.render import CompositorEffect

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def darkroom(addon: ModuleType, identity: Identity) -> SimpleNamespace:
    """Uses the installed extension's registration and vendored module identities."""
    load = partial(import_module, package=addon.__name__)
    render, catalog = load(".rasm_extension.render"), load(".catalog")

    def place(scene: bpy.types.Scene, effect: CompositorEffect, /, *, values: Mapping[Key, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        entry = settled(catalog.chain.placed(identity, scene, effect, render.Entry(record=settled(effect.seeded(scene)))))
        assert isinstance(entry, bpy.types.SceneCompositorEffect)
        if values is not None:
            settled(render.entered(identity, entry, values))
        return entry

    return SimpleNamespace(
        identity=identity,
        render=render,
        catalog=catalog,
        records=load(".rasm_records"),
        rendering=load(".rasm_rendering"),
        renders=load(".render.renders"),
        temporal=load(".render.temporal"),
        place=place,
    )


@pytest.fixture
def sampler(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> Iterator[PreviewSampler]:
    """Runs the extension's actual vendored preview service."""
    with preview_sampler(darkroom.identity, camera_scene, render_module=darkroom.render) as active:
        yield active
