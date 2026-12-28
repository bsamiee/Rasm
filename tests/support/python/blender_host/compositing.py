"""Compositor effects placed on a scene and the pixels they give, for suites naming this module in `pytest_plugins`."""

from collections.abc import Mapping

import bpy
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.catalog import SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, Entry
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.datablocks.rna.values import Value
from rasm.records.fields import Identifier
from rasm.render.previews.scene import PreviewScene
from rasm.render.previews.studio import CameraPose
from rasm.testing.outcomes import settled

# --- [TYPES] ----------------------------------------------------------------------------


class EffectPlacement(msgspec.Struct, frozen=True):
    """Places effects of an extension's catalog on a scene, and finds what was placed."""

    extension: Extension
    addon: Addon
    commands: EffectCommands

    def on(self, scene: bpy.types.Scene, /) -> SceneEffects:
        """Find the effects of a scene."""
        return self.commands.on(self.addon, scene)

    def held(self, entry: bpy.types.SceneCompositorEffect, /) -> PlacedEffect:
        """Find what a scene effect runs."""
        scene = entry.id_data
        assert isinstance(scene, bpy.types.Scene)
        return settled(self.on(scene).find(entry.name))

    def __call__(self, scene: bpy.types.Scene, effect: CompositorEffect, /, *, values: Mapping[Identifier, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        """Place an effect holding what the scene gives it, then set input `values` by key."""
        placed = settled(self.on(scene).place(self.extension.vendored(Entry)(settled(effect.seeded(scene)))))
        if values is not None:
            settled(placed.enter(values))
        assert isinstance(placed.owner, bpy.types.SceneCompositorEffect)
        return placed.owner


class PreviewSampler(msgspec.Struct, frozen=True):
    """Reads what compositor entries make of a plane of pixels, on the compositor device of its scene."""

    addon: Addon
    scene: bpy.types.Scene
    preview: PreviewScene

    def __call__(self, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: NDArray[numpy.float32], /, *, viewpoint: CameraPose | bpy.types.Object = CameraPose.TOP) -> NDArray[numpy.float32]:
        """Pass a plane through entries, seen from above or by a camera of the scene."""
        return settled(self.preview.sampled(self.addon, self.scene, entries, numpy.ascontiguousarray(plane, dtype=numpy.float32), viewpoint=viewpoint))


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def sampler(extension: Extension, addon: Addon, camera_scene: bpy.types.Scene) -> PreviewSampler:
    """Read pixels through effects of the extension, by the preview it bundles."""
    return PreviewSampler(addon, camera_scene, extension.vendored(PreviewScene)())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectPlacement", "PreviewSampler"]
