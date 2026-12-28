"""Every pass of one frame rendered into a lossless file."""

from contextlib import ExitStack
import os
from pathlib import Path

import bpy
from expression import Error, Ok
import PyOpenColorIO

from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.rna.writes import write
from rasm.rasters.color.processors import color_space
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.render.capture.files import exr_format
from rasm.render.capture.slots import private_slot
from rasm.render.execution.render import framed_region, render, RenderCall
from rasm.render.view_layers.passes import enable_passes, PassRequest
from rasm.render.view_layers.selection import layer_of, used

# --- [OPERATIONS] -----------------------------------------------------------------------


def capture_passes(
    scene: bpy.types.Scene,
    sample: SceneFrame,
    path: Path,
    config: PyOpenColorIO.Config,
    /,
    *,
    layers: tuple[str, ...] | None = None,
    passes: frozenset[str] = frozenset(),
    region: Rectangle | None = None,
) -> Outcome[Path]:
    """Renders a frame of a scene alone, without its effects, sequencer or own output, into a 32-bit multilayer EXR.

    Args:
        scene: Scene to render, back at its own frame afterwards.
        sample: Frame and share of the way to the next.
        path: File to write.
        config: Color definitions, whose scene-linear space the file is in.
        layers: View layers to render, `None` for those in use.
        passes: Data paths of the passes to turn on for each layer beside those already on, such as `use_pass_z`.
        region: Part of the frame the file holds alone, `None` for what the scene renders.

    Returns:
        The path, or the faults of a layer, a setting or the render.
    """
    settings = scene.render

    def captured(chosen: tuple[bpy.types.ViewLayer, ...], space: PyOpenColorIO.ColorSpace) -> Outcome[Path]:
        with ExitStack() as scope:
            SceneFrame.preserve(scope, scene)
            alone = write(
                settings,
                {
                    "use_compositing": False,
                    "use_sequencer": False,
                    "use_render_cache": False,
                    "use_file_extension": False,
                    "use_stamp": False,
                    "use_stamp_frame": True,
                    "use_stamp_scene": True,
                    "filepath": os.fsdecode(bpy.path.template_escape(os.fspath(path))),
                },
                scope=scope,
            )
            sample.apply(scene)
            requests = tuple(PassRequest(layer=held.name, passes=passes | {"use_pass_combined"}) for held in chosen)
            call = RenderCall(write=True, layers=tuple(held.name for held in chosen))
            return (
                alone
                .bind(lambda _: private_slot(scope, scene))
                .bind(lambda _: enable_passes(scene, requests, scope=scope))
                .bind(lambda _: Ok(None) if region is None else framed_region(scope, settings, region, crop=True))
                .bind(lambda _: scope.enter_context(exr_format(space.getName(), layered=True).held(settings.image_settings)))
                .bind(lambda _: render(scene, call, namespace=__name__))
                .bind(lambda files: Ok(path) if files else Error(Fault.of(Reason.FAILED, scene, path, member="a file of the render")))
            )

    chosen = Ok(used(scene)) if layers is None else accumulated(layer_of(scene, name) for name in layers)
    return chosen.bind(lambda held: color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR).bind(lambda space: captured(held, space)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
