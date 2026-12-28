"""Native library, geometry and compositor fixtures for extension cases."""

from collections.abc import Callable
from contextlib import ExitStack
from pathlib import Path
from typing import override

import bpy
from expression import Ok
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.blender_host.compositing import PreviewSampler
from rasm.blender_host.plugin import BlendFile, Extension
from rasm.compositing.effects.catalog import EffectCatalog, Phase, SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.nodes.expressions.values import Expr
from rasm.records.faults import Outcome
from rasm.render.previews.scene import PreviewScene
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

pytest_plugins = ("rasm.blender_host.addons", "rasm.blender_host.compositing")

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def linked(scene: bpy.types.Scene) -> Callable[[bpy.types.Mesh | bpy.types.Curve | bpy.types.Curves], bpy.types.Object]:
    """Link a geometric data-block to the current scene under its own name."""

    def place(data: bpy.types.Mesh | bpy.types.Curve | bpy.types.Curves) -> bpy.types.Object:
        obj = bpy.data.objects.new(data.name, data)
        scene.collection.objects.link(obj)
        return obj

    return place


@pytest.fixture
def detached_library(blend_file: BlendFile) -> Callable[[], Path]:
    """Save the source library and start a fresh Main database for importing it."""

    def detach() -> Path:
        blend_file.save()
        bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True)
        return blend_file.path

    return detach


@pytest.fixture
def eval_graph(extension: Extension, scene: bpy.types.Scene) -> Callable[[Callable[[GraphInputs], Expr | Outcome[Expr]], NDArray[numpy.float32], Mix], NDArray[numpy.float32]]:
    """Evaluate an authored graph without declaring unrelated effect settings."""

    def evaluate(graph: Callable[[GraphInputs], Expr | Outcome[Expr]], plane: NDArray[numpy.float32], mix: Mix, /) -> NDArray[numpy.float32]:
        class GraphSample(CompositorRecord, frozen=True, kw_only=True):
            @override
            def graph(self, shell: GraphInputs) -> Outcome[Expr]:
                term = graph(shell)
                return Ok(term) if isinstance(term, Expr) else term

        preview = PreviewScene()
        effect: CompositorEffect = CompositorEffect(GraphSample, mix=mix)
        with Registration(extension.package, (preview, effect.ownership), log=Telemetry).opened() as opened, ExitStack() as scope:
            addon = settled(opened)
            catalog = EffectCatalog(phases=(Phase(key="sample", members=(effect,)),))
            settled(SceneEffects(scene, catalog, addon.manifest.id).place(Entry(GraphSample()), scope=scope))
            return PreviewSampler(addon, scene, preview)(tuple(scene.compositor_effects), plane)

    return evaluate
