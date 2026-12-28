"""Native compositor capture settings and the passes of an exact scene frame."""

from contextlib import ExitStack
import os
from pathlib import Path

import bpy
from expression import NOTHING, Option, Some
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.evaluation.depsgraph import SceneSample
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.snapshots.restoration import temporary
from rasm.rasters.color.processors import color_space
from rasm.records.faults import Outcome
from rasm.render_outputs.view_layers.passes import PassRequest, required
from rasm.render_outputs.view_layers.selection import used
from rasm.render_sessions.capture.files import exr_format
from rasm.render_sessions.capture.results import added_slot, intermediate
from rasm.render_sessions.execution.render import NativeRenderer, RenderCall

# --- [OPERATIONS] -----------------------------------------------------------------------


def capture_passes(
    identity: Identity,
    scene: bpy.types.Scene,
    frame: int,
    path: Path,
    config: PyOpenColorIO.Config,
    *,
    subframe: float = 0.0,
    layer: Option[str] = NOTHING,
    passes: frozenset[Descriptor] = frozenset(),
    vectors: bool = False,
    depth: bool = False,
) -> Outcome[None]:
    """Capture an exact sample as private 32-bit multipart EXR, with native passes enabled for the selected layers."""
    call = RenderCall(write_still=True, review=False, layer=layer)
    settings = scene.render
    flags = passes.union(
        Descriptor(root=bpy.types.ViewLayer, prop=bpy.types.ViewLayer.bl_rna.properties[f"use_pass_{name}"]) for name, enabled in (("combined", True), ("vector", vectors), ("z", depth)) if enabled
    )

    def captured(selected: Option[bpy.types.ViewLayer], space: PyOpenColorIO.ColorSpace) -> Outcome[None]:
        with ExitStack() as scope:
            scope.enter_context(intermediate(identity, scene))
            SceneSample.preserve(scope, scene)
            temporary(
                scope,
                settings,
                use_compositing=False,
                use_sequencer=False,
                use_render_cache=False,
                use_file_extension=False,
                use_stamp=False,
                use_stamp_frame=True,
                use_stamp_scene=True,
                filepath=os.fsdecode(bpy.path.template_escape(os.fspath(path))),
            )
            SceneSample(frame, subframe).apply(scene)
            layers = selected.map(lambda held: (held,)).default_with(lambda: used(scene))
            requests = tuple(PassRequest(layer=held.name, flags=flags) for held in layers)
            return (
                added_slot(scope, scene)
                .bind(lambda _: required(scene, bpy.context, requests, scope=Some(scope)))
                .bind(lambda _: scope.enter_context(exr_format(space.getName(), layered=True).held(settings.image_settings)))
                .bind(lambda _: NativeRenderer().rendered(identity, scene, call))
                .map(lambda _: None)
            )

    return call.selected_layer(scene).bind(lambda selected: color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR).bind(lambda space: captured(selected, space)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["capture_passes"]
