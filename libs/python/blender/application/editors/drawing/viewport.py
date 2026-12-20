"""Draw a native 3D View into a framebuffer using explicit matrices."""

from contextlib import ExitStack
from functools import partial

import bpy
from expression import Ok, Some
from expression.extra.result import catch
import gpu
from mathutils import Matrix
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.editors.screens.areas import Located, region_in
from rasm.records.faults import Fault, Outcome, typed


def render_viewport(
    buffer: gpu.types.GPUOffScreen,
    located: Located,
    scene: bpy.types.Scene,
    view_layer: bpy.types.ViewLayer,
    view: Matrix,
    projection: Matrix,
    *,
    do_color_management: bool = False,
    draw_background: bool = True,
    draw_overlays: bool = False,
) -> Outcome[None]:
    """Renders the evaluated viewport into a caller-owned target."""

    def painted(editor: bpy.types.SpaceView3D, region: bpy.types.Region) -> Outcome[None]:
        overlay = editor.overlay
        with msgspec.structs.replace(located, region=Some(region)).override, ExitStack() as stack:
            stack.callback(gpu.state.viewport_set, *gpu.state.viewport_get())
            stack.callback(gpu.state.scissor_set, *gpu.state.scissor_get())
            if overlay.show_overlays != draw_overlays:
                stack.callback(setattr, overlay, "show_overlays", overlay.show_overlays)
                overlay.show_overlays = draw_overlays
            return catch(buffer.draw_view3d, exception=RuntimeError)(
                scene, view_layer, editor, region, view, projection, do_color_management=do_color_management, draw_background=draw_background
            ).map_error(partial(Fault.of, HostReason.REFUSED, "gpu.types.GPUOffScreen.draw_view3d"))

    return typed(bpy.types.SpaceView3D, located.area, located.area.spaces.active).bind(
        lambda editor: located.region.filter(lambda region: region.type == "WINDOW").map(Ok).default_with(lambda: region_in(located.area)).bind(partial(painted, editor))
    )


__all__ = ["render_viewport"]
