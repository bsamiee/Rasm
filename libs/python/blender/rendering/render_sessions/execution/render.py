"""Scoped Blender render calls and their native parameters."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
from typing import TYPE_CHECKING, TypeGuard

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.evaluation.depsgraph import SceneSample
from rasm.datablocks.operators import called, Setting
from rasm.datablocks.snapshots.restoration import temporary
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.render_jobs.queues.inventory import Frames
from rasm.render_outputs.files.receipts import animation_files, still_files
from rasm.render_outputs.view_layers.selection import layer_of, solo_uses, used
from rasm.render_sessions.capture.results import RENDER_ORIGINS
from rasm.render_sessions.execution.engine import Tile

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class RenderCall(msgspec.Struct, frozen=True, kw_only=True):
    """Native render options and an optional raw producer indexed by whole scene frame."""

    animation: bool = False
    write_still: bool = False
    layer: Option[str] = NOTHING
    frame_start: Option[int] = NOTHING
    frame_end: Option[int] = NOTHING
    review: bool = True
    raw: Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None = None

    def native_parameters(self) -> dict[str, Setting | Option[Setting]]:
        """Returns only settings accepted by the native render operators."""
        return {"animation": self.animation, "write_still": self.write_still, "layer": self.layer.filter(lambda _: not self.animation), "frame_start": self.frame_start, "frame_end": self.frame_end}

    def frames(self, scene: bpy.types.Scene, /) -> Outcome[range]:
        """Resolves the native inclusive animation range or the current still frame."""
        match self.animation:
            case False:
                return Ok(range(scene.frame_current, scene.frame_current + 1))
            case True:
                start, end = self.frame_start.default_value(scene.frame_start), self.frame_end.default_value(scene.frame_end)
                return Ok(Frames(start=start, end=end, step=scene.frame_step).numbers) if start <= end else Error(Fault.of(Reason.OUTSIDE, scene, (start, end), member="animation frame range"))

    def selected_layer(self, scene: bpy.types.Scene, /) -> Outcome[Option[bpy.types.ViewLayer]]:
        """Resolves the requested layer against the render scene, absent for a multilayer render."""
        return self.layer.map(lambda name: layer_of(scene, name).map(Some)).default_value(Ok(NOTHING))


type Render = Callable[[Identity, bpy.types.Scene, RenderCall], Outcome[frozenset[rna_enums.OperatorReturnItems]]]

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def render_scope(scene: bpy.types.Scene, layer: Option[bpy.types.ViewLayer]) -> Generator[None]:
    """Holds the producing scene, native interface lock (`use_lock_interface = True`), and layer policy."""
    settings = scene.render
    with ExitStack() as scope, bpy.context.temp_override(scene=scene):
        temporary(scope, settings, use_lock_interface=True, use_single_layer=layer.is_some() or settings.use_single_layer)
        seq.iter(lambda entry: temporary(scope, entry[0], use=entry[1]))(entry for chosen in layer.to_list() for entry in solo_uses(chosen) if entry[0].use != entry[1])
        active = bpy.context.view_layer
        chosen = layer.default_with(lambda: active if active is not None and active.id_data == scene and active.use else next(iter(used(scene)), scene.view_layers[0]))
        with bpy.context.temp_override(view_layer=chosen):
            yield


def native(identity: Identity, scene: bpy.types.Scene, call: RenderCall) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Renders under the native interface lock and collects written output receipts."""
    receipts = (Some(animation_files) if scene.render.save_output else NOTHING) if call.animation else Some(still_files).filter(lambda _: call.write_still)

    def rendered_layer(layer: Option[bpy.types.ViewLayer]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        origin = identity.scheduler.origin()
        with render_scope(scene, layer), ExitStack() as scope, RENDER_ORIGINS[identity].requested(scene, call.layer, receipts, animation=call.animation, review=call.review, origin=origin) as request:
            seq.iter(partial(SceneSample.preserve, scope))(Some(scene).filter(lambda _: call.animation).to_list())
            return combined(called(bpy.ops.render.render, call.native_parameters()), request.outcome).map(lambda first, _: first)

    return call.selected_layer(scene).bind(rendered_layer)


def reads_render(node: bpy.types.Node) -> TypeGuard[bpy.types.CompositorNodeRLayers | bpy.types.CompositorNodeCryptomatteV2]:
    """Answers whether a compositor node reads a scene render: a Render Layers node, or a Cryptomatte node sourcing the render."""
    match node:
        case bpy.types.CompositorNodeRLayers() | bpy.types.CompositorNodeCryptomatteV2(source="RENDER"):
            return True
        case _:
            return False


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Render", "RenderCall", "native", "render_scope"]
