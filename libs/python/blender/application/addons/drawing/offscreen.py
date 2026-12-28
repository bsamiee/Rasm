"""Images drawn off screen, from a drawing or from a 3D View."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from typing import Final, Literal, TypedDict, Unpack

import bpy
from cachetools import LRUCache
from expression import NOTHING, Ok
import gpu
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.framebuffer import depth_tested, pixel_projection, read_pixels
from rasm.addons.drawing.textures import ensure_gpu
from rasm.addons.lifecycle.resources import bounded_cache, Resource
from rasm.addons.rectangles import Rect
from rasm.addons.screens.areas import EditorArea
from rasm.addons.theme import CLEAR
from rasm.datablocks.errors import bpy_call
from rasm.records.faults import Outcome, typed

# --- [TYPES] ----------------------------------------------------------------------------


class ViewportOptions(TypedDict, total=False):
    """What a 3D View renders. Left out, the camera, scene and view layer are the ones it shows, with its background, without overlays, in linear light.

    A view layer brings its scene, and a scene no window shows its first view layer.
    """

    view: Matrix
    projection: Matrix
    scene: bpy.types.Scene
    view_layer: bpy.types.ViewLayer
    do_color_management: bool
    draw_background: bool
    draw_overlays: bool


class Offscreen(msgspec.Struct, frozen=True, kw_only=True):
    """Size and precision of an image to draw off screen."""

    width: int
    height: int
    format: Literal["RGBA8", "RGBA16", "RGBA16F", "RGBA32F"] = "RGBA8"

    @property
    def bounds(self) -> Rect:
        """The whole image in its own pixels."""
        return Rect(0.0, 0.0, self.width, self.height)

    def drawn(self, canvas: Canvas, draw: Callable[[Canvas], object], *, data: gpu.types.Buffer | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Returns a drawing made with a canvas's sizes and colors over the empty image, as RGBA rows with the top row first."""
        pixels = msgspec.structs.replace(canvas, extent=self.bounds, clipping=None, pointer=NOTHING)

        def painted(target: gpu.types.GPUOffScreen) -> Outcome[NDArray[numpy.float32]]:
            with pixel_projection(target) as framebuffer, pixels.drawn(), depth_tested("NONE"):
                framebuffer.clear(color=CLEAR, depth=1.0)
                draw(pixels)
                return read_pixels(self.bounds, data=data)

        with self.opened() as target:
            return target.bind(painted)

    def viewport(self, area: EditorArea, /, **options: Unpack[ViewportOptions]) -> Outcome[NDArray[numpy.float32]]:
        """Returns what a 3D View renders at this size, as RGBA rows with the top row first."""

        def read(target: gpu.types.GPUOffScreen) -> Outcome[NDArray[numpy.float32]]:
            with pixel_projection(target):
                return read_pixels(self.bounds)

        with self.opened() as target:
            return target.bind(lambda held: render_viewport(held, area, **options).bind(lambda _: read(held)))

    @contextmanager
    def opened(self) -> Generator[Outcome[gpu.types.GPUOffScreen]]:
        """Holds a target with color and depth for the scope."""
        target = self._allocated()
        try:
            yield target
        finally:
            if isinstance(target, Ok):
                target.ok.free()

    def lent[T](self, addon: Addon, consume: Callable[[gpu.types.GPUOffScreen, gpu.types.Buffer | None], Outcome[T]], /, *, readback: bool = False) -> Outcome[T]:
        """Lends a function the target kept from earlier draws of this size, with a buffer to read its pixels through when `readback` asks for one.

        `OFFSCREENS` keeps the targets and is among the extension's declarations. One in use is lent to nobody else.

        Returns:
            What the function returns, or the refusal of a new target.
        """
        idle = OFFSCREENS[addon]
        held = idle.pop(self, None)

        def used(target: gpu.types.GPUOffScreen, data: gpu.types.Buffer | None = None) -> Outcome[T]:
            data = gpu.types.Buffer("FLOAT", (self.height, self.width, 4)) if readback and data is None else data
            try:
                return consume(target, data)
            finally:
                idle[self] = target, data

        return self._allocated().bind(used) if held is None else used(*held)

    def _allocated(self) -> Outcome[gpu.types.GPUOffScreen]:
        return ensure_gpu().bind(lambda _: bpy_call(self, gpu.types.GPUOffScreen, self.width, self.height, format=self.format))


# --- [OPERATIONS] -----------------------------------------------------------------------


def render_viewport(target: gpu.types.GPUOffScreen, area: EditorArea, /, **options: Unpack[ViewportOptions]) -> Outcome[None]:
    """Renders a 3D View into a target its caller holds."""
    render, stated, window, layer = target.draw_view3d, (options.get("view"), options.get("projection")), area.window, options.get("view_layer")
    owner = None if layer is None else layer.id_data
    scene = options.get("scene") or (owner if isinstance(owner, bpy.types.Scene) else window.scene)

    def seen(editor: bpy.types.SpaceView3D, region: bpy.types.Region) -> Outcome[tuple[Matrix, Matrix]]:
        match stated:
            case Matrix() as view, Matrix() as projection:
                return Ok((view, projection))
            case view, projection:
                return typed(bpy.types.RegionView3D, region, region.data or editor.region_3d).map(
                    lambda shown: (shown.view_matrix if view is None else view, shown.window_matrix if projection is None else projection)
                )

    def painted(editor: bpy.types.SpaceView3D, at: EditorArea, region: bpy.types.Region, matrices: tuple[Matrix, Matrix]) -> Outcome[None]:
        overlay, overlaid = editor.overlay, options.get("draw_overlays", False)
        with at.override, ExitStack() as stack:
            stack.callback(gpu.state.viewport_set, *gpu.state.viewport_get())
            stack.callback(gpu.state.scissor_set, *gpu.state.scissor_get())
            if overlay.show_overlays != overlaid:
                stack.callback(setattr, overlay, "show_overlays", overlay.show_overlays)
                overlay.show_overlays = overlaid
            return bpy_call(
                render,
                render,
                scene,
                layer or (window.view_layer if window.scene == scene else scene.view_layers[0]),
                editor,
                region,
                *matrices,
                do_color_management=options.get("do_color_management", False),
                draw_background=options.get("draw_background", True),
            )

    def rendered(editor: bpy.types.SpaceView3D, at: EditorArea) -> Outcome[None]:
        return at.region_of().bind(lambda region: seen(editor, region).bind(partial(painted, editor, at, region)))

    return typed(bpy.types.SpaceView3D, area.area, area.area.spaces.active).bind(lambda editor: area.within().bind(partial(rendered, editor)))


# --- [COMPOSITION] ----------------------------------------------------------------------

OFFSCREENS: Final[Resource[LRUCache[Offscreen, tuple[gpu.types.GPUOffScreen, gpu.types.Buffer | None]]]] = bounded_cache(16)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OFFSCREENS", "Offscreen", "render_viewport"]
