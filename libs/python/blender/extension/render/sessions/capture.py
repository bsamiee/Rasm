"""Native compositor capture settings and the passes of an exact scene frame."""

from contextlib import ExitStack
import os
from pathlib import Path

import bpy
from expression.collections import seq
import PyOpenColorIO

from rasm.records.faults import Outcome

from ...data.lifecycle.identity import Identity
from ..layers.passes import used
from ..outputs.formats import Colorspace, OutputFormat
from ..outputs.results import intermediate
from .execution import native, RenderCall, restore_frame

# --- [OPERATIONS] -----------------------------------------------------------------------


def temporary(scope: ExitStack, owner: object, **members: object) -> None:
    """Applies native settings while retaining their values for scope exit."""

    def write_member(member: tuple[str, object]) -> None:
        name, val = member
        scope.callback(setattr, owner, name, getattr(owner, name))
        setattr(owner, name, val)

    seq.iter(write_member)(members.items())


def capture_format(config: PyOpenColorIO.Config, *, layered: bool) -> OutputFormat:
    """Builds a scene-linear, full-float 32-bit, lossless multi-part EXR format (`use_exr_interleave=False`) for private passes."""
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
        linear_colorspace_settings=Colorspace(name=config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR).getName()),
    )


def capture_passes(identity: Identity, scene: bpy.types.Scene, frame: int, path: Path, config: PyOpenColorIO.Config, *, vectors: bool = False, depth: bool = False) -> Outcome[None]:
    """Captures native 32-bit multi-part EXR passes from one exact frame without publishing render receipts or compositor files."""
    settings = scene.render
    with ExitStack() as scope, bpy.context.temp_override(scene=scene):
        scope.enter_context(intermediate(identity, scene))
        scope.callback(restore_frame, scene, scene.frame_current, scene.frame_subframe, scene.camera)
        temporary(
            scope,
            settings,
            use_lock_interface=True,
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
        scene.frame_set(frame)
        return scope.enter_context(capture_format(config, layered=True).held(settings.image_settings)).bind(lambda _: native(identity, scene, RenderCall(write_still=True))).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["capture_format", "capture_passes", "temporary"]
