"""Renders of an add-on, whose files are finished and whose pictures reach its readers."""

from typing import ClassVar, Protocol

import bpy
from expression import Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declaration
from rasm.records.faults import Outcome
from rasm.render.capture.results import frame_delivery, RENDER_ORIGINS
from rasm.render.execution.render import FrameFinished, render, RenderCall
from rasm.render.files.written import Written

# --- [TYPES] ----------------------------------------------------------------------------


class Renderer(Protocol):
    """Runs render calls, through Blender alone or with images of its own prepared for each frame."""

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declarations registered before a render runs."""
        ...

    def prepares(self, addon: Addon, scene: bpy.types.Scene, /) -> Outcome[bool]:
        """Whether the scene needs work Blender alone leaves out, so a worker rendering it needs this renderer."""
        ...

    def rendered(self, addon: Addon, scene: bpy.types.Scene, call: RenderCall, /, *, finished: FrameFinished | None = None) -> Outcome[tuple[Written, ...]]:
        """Renders the call and returns the files it wrote. `finished` takes each frame in place of `frame_delivery`."""
        ...


class NativeRenderer(msgspec.Struct, frozen=True):
    """Renders through Blender alone."""

    prerequisites: ClassVar[tuple[Declaration, ...]] = (RENDER_ORIGINS,)

    @staticmethod
    def prepares(_addon: Addon, _scene: bpy.types.Scene, /) -> Outcome[bool]:
        """Needs nothing beyond Blender."""
        return Ok(False)

    @staticmethod
    def rendered(addon: Addon, scene: bpy.types.Scene, call: RenderCall, /, *, finished: FrameFinished | None = None) -> Outcome[tuple[Written, ...]]:
        """Renders the call and returns the files it wrote."""
        return render(scene, call, namespace=addon.manifest.id, finished=frame_delivery(addon, scene, layers=call.layers) if finished is None else finished)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NativeRenderer", "Renderer"]
