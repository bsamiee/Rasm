"""Compositor effects placed on a scene and the pixels they give, for suites naming this module in `pytest_plugins`."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
import sys
from types import MappingProxyType

import bpy
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.catalog import EffectCatalog, Phase, SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry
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

    def effect[R: CompositorRecord](self, kind: type[R], /) -> CompositorEffect[R]:
        """Find the declaration for a record in the extension's own catalog."""
        return settled(self.commands.catalog.find(self.extension.vendored(kind)))

    def held(self, entry: bpy.types.SceneCompositorEffect, /) -> PlacedEffect:
        """Find what a scene effect runs."""
        scene = entry.id_data
        assert isinstance(scene, bpy.types.Scene)
        return settled(self.on(scene).find(entry.name))

    def __call__(self, scene: bpy.types.Scene, effect: CompositorEffect | type[CompositorRecord], /, *, values: Mapping[Identifier, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        """Place an effect holding what the scene gives it, then set input `values` by key."""
        declaration = self.effect(effect) if isinstance(effect, type) else effect
        placed = settled(self.on(scene).place(self.extension.vendored(Entry)(settled(declaration.seeded(scene)))))
        if values is not None:
            settled(placed.enter(values))
        assert isinstance(placed.owner, bpy.types.SceneCompositorEffect)
        return placed.owner


class EffectPreview(msgspec.Struct, frozen=True):
    """Reads what compositor entries or effect records make of a plane of pixels on the scene's compositor device."""

    addon: Addon
    scene: bpy.types.Scene
    preview: PreviewScene

    def sample(self, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: NDArray[numpy.float32], /, *, viewpoint: CameraPose | bpy.types.Object = CameraPose.TOP) -> NDArray[numpy.float32]:
        """Pass a plane through entries, seen from above or by a camera of the scene."""
        return settled(self.preview.sampled(self.addon, self.scene, entries, numpy.ascontiguousarray(plane, dtype=numpy.float32), viewpoint=viewpoint))

    def offering(self, *records: type[CompositorRecord]) -> SceneEffects:
        """Find the effects of the scene, by a catalog of what the modules of these records make of them, in this order."""
        found = (held for record in records for held in vars(sys.modules[record.__module__]).values() if isinstance(held, CompositorEffect) and held.record is record)
        return SceneEffects(self.scene, EffectCatalog(phases=(Phase(key="shown", members=tuple(found)),)), self.addon.manifest.id)

    def __call__(
        self, plane: NDArray[numpy.float32], /, *records: CompositorRecord, viewpoint: CameraPose | bpy.types.Object = CameraPose.TOP, hidden: Mapping[Identifier, Value] = MappingProxyType({})
    ) -> NDArray[numpy.float32]:
        """Pass a plane through effects in the order given, which the scene has for as long. `hidden` enters inputs of the last one that no record shows."""
        effects = self.offering(*dict.fromkeys(type(record) for record in records))
        self.scene.render.resolution_y, self.scene.render.resolution_x = plane.shape[:2]
        with ExitStack() as scope:
            *_, last = [settled(effects.place(Entry(record), scope=scope)) for record in records]
            settled(last.enter(hidden, scope=scope))
            return self.sample(tuple(self.scene.compositor_effects), plane, viewpoint=viewpoint)


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def shown(registered: Registered, camera_scene: bpy.types.Scene) -> EffectPreview:
    """Show what effects do to a plane, seen by the preview of an extension that registers nothing else."""
    preview = PreviewScene()
    return EffectPreview(registered((preview,)), camera_scene, preview)


@pytest.fixture
def sampler(extension: Extension, addon: Addon, camera_scene: bpy.types.Scene) -> Callable[[tuple[bpy.types.SceneCompositorEffect, ...], NDArray[numpy.float32]], NDArray[numpy.float32]]:
    """Read pixels through effects of the extension, by the preview it bundles."""
    return EffectPreview(addon, camera_scene, extension.vendored(PreviewScene)()).sample


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectPlacement", "EffectPreview"]
