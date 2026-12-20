"""Native compositor capture settings and the passes of an exact scene frame."""

from contextlib import ExitStack
import os
from pathlib import Path

import bpy
from expression.collections import seq
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.evaluation.depsgraph import SceneSample
from rasm.datablocks.snapshots.restoration import temporary
from rasm.records.faults import Outcome
from rasm.render_outputs.formats.images import Colorspace, OutputFormat
from rasm.render_outputs.view_layers.selection import used
from rasm.render_sessions.capture.results import intermediate
from rasm.render_sessions.execution.render import native, RenderCall

# --- [OPERATIONS] -----------------------------------------------------------------------


def capture_format(config: PyOpenColorIO.Config, *, layered: bool = False, role: str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> OutputFormat:
    """Builds lossless full-float OpenEXR capture for color or data, one part per layer and view."""
    return OutputFormat(
        media_type="MULTI_LAYER_IMAGE" if layered else "IMAGE",
        file_format="OPEN_EXR_MULTILAYER" if layered else "OPEN_EXR",
        color_mode="RGBA",
        color_depth="32",
        exr_codec="ZIP",
        use_exr_interleave=False,
        use_preview=False,
        views_format="MULTIVIEW",
        color_management="OVERRIDE",
        linear_colorspace_settings=Colorspace(name=config.getColorSpace(role).getName()),
    )


def capture_passes(
    identity: Identity, scene: bpy.types.Scene, frame: int, path: Path, config: PyOpenColorIO.Config, *, subframe: float = 0.0, vectors: bool = False, depth: bool = False
) -> Outcome[None]:
    """Captures native 32-bit multi-part EXR passes from one exact frame without publishing render receipts or compositor files."""
    settings = scene.render
    with ExitStack() as scope:
        scope.enter_context(intermediate(identity, scene))
        SceneSample.preserve(scope, scene)
        temporary(
            scope,
            settings,
            use_compositing=False,
            use_sequencer=False,
            use_render_cache=False,
            use_stamp=False,
            use_stamp_frame=True,
            use_stamp_scene=True,
            filepath=os.fsdecode(bpy.path.template_escape(os.fspath(path))),
        )
        passes = {"use_pass_combined": True, **({"use_pass_vector": True} if vectors else {}), **({"use_pass_z": True} if depth else {})}
        seq.iter(lambda layer: temporary(scope, layer, **passes))(used(scene))
        SceneSample(frame, subframe).apply(scene)
        return scope.enter_context(capture_format(config, layered=True).held(settings.image_settings)).bind(lambda _: native(identity, scene, RenderCall(write_still=True))).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["capture_format", "capture_passes"]
