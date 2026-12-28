"""Compositor effects placed on a scene and the pixels they give, for suites naming this module in `pytest_plugins`."""

from collections.abc import Mapping
from contextlib import ExitStack

import bpy
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.plugin import Extension
from rasm.blender_host.scenes import passthrough_sockets
from rasm.compositing.effects.entries import added_entry
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Entry
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.rna.values import Value
from rasm.records.fields import Identifier
from rasm.render_sessions.previews.rig import CameraPose
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.testing.outcomes import settled

# --- [TYPES] ----------------------------------------------------------------------------


class EffectPlacement(msgspec.Struct, frozen=True):
    """Places effects of an extension's catalog on a scene."""

    extension: Extension
    identity: Identity
    catalog: SceneEffects

    def __call__(
        self, scene: bpy.types.Scene, effect: CompositorEffect, /, *, record: CompositorRecord | None = None, values: Mapping[Identifier, Value] | None = None
    ) -> bpy.types.SceneCompositorEffect:
        """Place an effect holding `record`, or what the scene gives it, then set input `values` by key."""
        entry = self.extension.vendored(Entry)(settled(effect.seeded(scene)) if record is None else record)
        placed = settled(self.catalog.placed(self.identity, scene, effect, entry))
        if values is not None:
            settled(self.extension.vendored(entered)(self.identity, placed, values))
        return placed


class PreviewSampler(msgspec.Struct, frozen=True):
    """Reads what compositor entries make of a plane of pixels, on the compositor device of its scene."""

    identity: Identity
    scene: bpy.types.Scene
    preview: PreviewScene

    def __call__(
        self, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: NDArray[numpy.float32], /, *, alpha: bool = False, viewpoint: CameraPose | bpy.types.Object | None = None
    ) -> NDArray[numpy.float32]:
        """Pass a plane through entries, reading alpha from a second preview that shows it as gray."""

        def sampled(active: tuple[bpy.types.SceneCompositorEffect, ...]) -> NDArray[numpy.float32]:
            return settled(self.preview.sampled(self.identity, self.scene, active, numpy.ascontiguousarray(plane, dtype=numpy.float32), viewpoint=viewpoint))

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
    return settled(added_entry(scope, scene, tree))


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def sampler(extension: Extension, identity: Identity, camera_scene: bpy.types.Scene) -> PreviewSampler:
    """Read pixels through effects of the extension, by the preview it bundles."""
    return PreviewSampler(identity, camera_scene, extension.vendored(PreviewScene)())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectPlacement", "PreviewSampler"]
