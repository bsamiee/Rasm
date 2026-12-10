"""Installed Darkroom catalog and vendored compositor sampler."""

from collections.abc import Iterator, Mapping
from functools import partial
from importlib import import_module
from types import ModuleType

import bpy
import msgspec
import pytest

from rasm.blender_host.plugin import preview_sampler, PreviewSampler
from rasm.testing import settled
from rasm_extension.data import Identity, Key, Value
from rasm_extension.render import CompositorEffect

# --- [MODELS] ---------------------------------------------------------------------------


class DarkroomHost(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Actual installed identity, effect catalog and vendored modules."""

    identity: Identity
    render: ModuleType
    catalog: ModuleType
    records: ModuleType
    rendering: ModuleType
    renders: ModuleType
    temporal: ModuleType

    def place(self, scene: bpy.types.Scene, effect: CompositorEffect, /, *, values: Mapping[Key, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        """Places an effect at its catalog rank with seeded or explicit values."""
        entry = settled(self.catalog.chain.placed(self.identity, scene, effect, self.render.Entry(record=settled(effect.seeded(scene)))))
        if values is not None:
            settled(self.render.entered(self.identity, entry, values))
        return entry


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def darkroom(addon: ModuleType, identity: Identity) -> DarkroomHost:
    """Uses the installed extension's registration and module identities."""
    load = partial(import_module, package=addon.__name__)
    return DarkroomHost(
        identity=identity,
        render=load(".rasm_extension.render"),
        catalog=load(".catalog"),
        records=load(".rasm_records"),
        rendering=load(".rasm_rendering"),
        renders=load(".render.renders"),
        temporal=load(".render.temporal"),
    )


@pytest.fixture
def sampler(darkroom: DarkroomHost, camera_scene: bpy.types.Scene) -> Iterator[PreviewSampler]:
    """Runs the extension's actual vendored preview service."""
    with preview_sampler(darkroom.identity, camera_scene, render_module=darkroom.render) as active:
        yield active
