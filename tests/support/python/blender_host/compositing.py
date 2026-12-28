"""Compositor effects placed on a scene and the pixels they give, for suites naming this module in `pytest_plugins`."""

from collections.abc import Mapping
from contextlib import ExitStack

import bpy
from expression import Option
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.plugin import Extension
from rasm.blender_host.scenes import passthrough_sockets
from rasm.compositing.effects.catalog import SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry, Prepared, Stage, StagedEffect
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.datablocks.rna.values import Value
from rasm.rasters.frames import Raster
from rasm.rasters.sampling.integration import Precision
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier
from rasm.render.compositor_effects import add_effect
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

    def __call__(
        self, scene: bpy.types.Scene, effect: CompositorEffect, /, *, record: CompositorRecord | None = None, values: Mapping[Identifier, Value] | None = None
    ) -> bpy.types.SceneCompositorEffect:
        """Place an effect holding `record`, or what the scene gives it, then set input `values` by key."""
        entry = self.extension.vendored(Entry)(settled(effect.seeded(scene)) if record is None else record)
        placed = settled(self.on(scene).place(entry))
        if values is not None:
            settled(placed.enter(values))
        assert isinstance(placed.owner, bpy.types.SceneCompositorEffect)
        return placed.owner


class EffectPreparation(msgspec.Struct, frozen=True):
    """Works a staged effect out over a plane of pixels, outside the compositor."""

    extension: Extension
    addon: Addon
    scene: bpy.types.Scene
    config: PyOpenColorIO.Config

    def __call__(self, effect: CompositorEffect[StagedEffect], plane: NDArray[numpy.float32], values: Mapping[Identifier, Value], precision: Precision | None = None, /) -> Outcome[Option[Prepared]]:
        """Prepare the effect with these input values by key, every other control at its default."""
        frames = self.extension.module(Raster.__module__)
        raster = frames.Raster(bounds=frames.Rectangle(), shape=plane.shape[:2])
        plain = self.extension.vendored(Entry)(effect.record())
        held = {**effect.values(plain), **values}
        stage = self.extension.vendored(Stage)(
            namespace=self.addon.manifest.id,
            name=effect.title,
            values=held,
            config=self.config,
            image=OpenImageIO.ImageBuf(plane),
            rasters=(raster, raster),
            scene=self.scene,
            precision=self.extension.vendored(Precision)() if precision is None else precision,
        )
        return effect.filled(plain, held).bind(lambda entry: entry.record.prepare(stage))


class PreviewSampler(msgspec.Struct, frozen=True):
    """Reads what compositor entries make of a plane of pixels, on the compositor device of its scene."""

    addon: Addon
    scene: bpy.types.Scene
    preview: PreviewScene

    def __call__(
        self, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: NDArray[numpy.float32], /, *, alpha: bool = False, viewpoint: CameraPose | bpy.types.Object | None = None
    ) -> NDArray[numpy.float32]:
        """Pass a plane through entries, reading alpha from a second preview that shows it as gray."""

        def sampled(active: tuple[bpy.types.SceneCompositorEffect, ...]) -> NDArray[numpy.float32]:
            return settled(self.preview.sampled(self.addon, self.scene, active, numpy.ascontiguousarray(plane, dtype=numpy.float32), viewpoint=viewpoint))

        if not alpha:
            return sampled(entries)
        with ExitStack() as scope:
            gray = sampled((*entries, _alpha_as_gray(scope, self.scene)))
        return numpy.concatenate((sampled(entries)[..., :3], gray[..., :1]), axis=-1)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _alpha_as_gray(scope: ExitStack, scene: bpy.types.Scene, /) -> bpy.types.SceneCompositorEffect:
    tree = bpy.data.node_groups.new("Alpha", "CompositorNodeTree")
    assert tree is not None
    scope.callback(bpy.data.node_groups.remove, tree)
    passthrough_sockets(tree, "Image", bpy.types.NodeSocketColor)
    kinds = (bpy.types.NodeGroupInput, bpy.types.CompositorNodeSeparateColor, bpy.types.CompositorNodeCombineColor, bpy.types.NodeGroupOutput)
    source, separate, combine, result = (tree.nodes.new(kind.__name__) for kind in kinds)
    tree.links.new(source.outputs["Image"], separate.inputs["Image"])
    for channel in ("Red", "Green", "Blue"):
        tree.links.new(separate.outputs["Alpha"], combine.inputs[channel])
    tree.links.new(combine.outputs["Image"], result.inputs["Image"])
    return settled(add_effect(scene, tree, scope=scope))


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def sampler(extension: Extension, addon: Addon, camera_scene: bpy.types.Scene) -> PreviewSampler:
    """Read pixels through effects of the extension, by the preview it bundles."""
    return PreviewSampler(addon, camera_scene, extension.vendored(PreviewScene)())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectPlacement", "EffectPreparation", "PreviewSampler"]
