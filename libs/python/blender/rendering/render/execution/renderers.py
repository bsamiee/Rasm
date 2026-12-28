"""What runs a render call: Blender alone, or a renderer that prepares pictures of its own for each frame."""

from typing import Final, Protocol

import bpy
from expression import Ok
import msgspec

from rasm.records.faults import Outcome
from rasm.render.execution.render import FrameFinished, render, RenderCall
from rasm.render.files.written import Written

# --- [TYPES] ----------------------------------------------------------------------------


class Renderer(Protocol):
    """Runs render calls as `render` does, with work of its own beside Blender's."""

    def prepares(self, scene: bpy.types.Scene, /, *, namespace: str) -> Outcome[bool]:
        """Whether the scene needs work Blender alone leaves out, so a worker rendering it needs this renderer."""
        ...

    def render(self, scene: bpy.types.Scene, call: RenderCall | None = None, /, *, namespace: str, finished: FrameFinished | None = None) -> Outcome[tuple[Written, ...]]:
        """Renders part of a scene and returns every file it wrote."""
        ...


class NativeRenderer(msgspec.Struct, frozen=True):
    """Renders through Blender alone."""

    render = staticmethod(render)

    @staticmethod
    def prepares(_scene: bpy.types.Scene, /, *, namespace: str) -> Outcome[bool]:
        """Needs nothing beyond Blender."""
        del namespace
        return Ok(False)


NATIVE_RENDERER: Final = NativeRenderer()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Renderer"]
