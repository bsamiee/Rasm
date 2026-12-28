"""Scoped Blender render calls and their native parameters."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
from typing import ClassVar, Protocol, TYPE_CHECKING, TypeGuard

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Declaration
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import RnaOwner
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.restoration import temporary
from rasm.nodes.trees.traversal import nested
from rasm.rasters.geometry.frames import Raster
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.transactions import unwrap
from rasm.records.traversal import reachable
from rasm.render_jobs.queues.inventory import Frames
from rasm.render_outputs.files.receipts import animation_files, still_files
from rasm.render_outputs.view_layers.selection import layer_of, solo_uses, used
from rasm.render_sessions.capture.results import RENDER_ORIGINS
from rasm.render_sessions.execution.engine import Tile

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class RenderCall(msgspec.Struct, frozen=True, kw_only=True):
    """One render of a scene, with the values it holds until it ends.

    A renderer that prepares images reads the last two fields: `raw` supplies passes by whole scene frame, and `rasters` states the data and camera grids in place of the scene's own framing.
    """

    animation: bool = False
    write_still: bool = False
    layer: Option[str] = NOTHING
    camera: Option[str] = NOTHING
    values: tuple[tuple[RnaOwner, Snapshot], ...] = ()
    frame_start: Option[int] = NOTHING
    frame_end: Option[int] = NOTHING
    review: bool = True
    raw: Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None = None
    rasters: Option[tuple[Raster, Raster]] = NOTHING

    def native_parameters(self) -> dict[str, OperatorValue | Option[OperatorValue]]:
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


class Renderer(Protocol):
    """Runs render calls, through Blender alone or with images of its own prepared for each frame."""

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declarations registered before a render runs."""
        ...

    def prepares(self, identity: Identity, scene: bpy.types.Scene, /) -> Outcome[bool]:
        """Whether the scene needs work Blender alone leaves out, so a worker rendering it needs this renderer."""
        ...

    def rendered(self, identity: Identity, scene: bpy.types.Scene, call: RenderCall, /) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        """Renders the call and returns Blender's answer."""
        ...


class NativeRenderer(msgspec.Struct, frozen=True):
    """Renders through Blender alone."""

    prerequisites: ClassVar[tuple[Declaration, ...]] = (RENDER_ORIGINS,)

    @staticmethod
    def prepares(_identity: Identity, _scene: bpy.types.Scene, /) -> Outcome[bool]:
        """Needs nothing beyond Blender."""
        return Ok(False)

    def rendered(self, identity: Identity, scene: bpy.types.Scene, call: RenderCall, /) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        """Renders under the native interface lock and collects written output receipts."""
        if call.raw is not None:
            return Error(Fault.of(Reason.OUTSIDE, type(self), call.raw, member="a render without supplied passes"))
        origin = identity.scheduler.origin()

        def answered(_: None) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            receipts = (Some(animation_files) if scene.render.save_output else NOTHING) if call.animation else Some(still_files).filter(lambda _: call.write_still)
            with RENDER_ORIGINS[identity].requested(scene, call.layer, receipts, animation=call.animation, review=call.review, origin=origin) as request:
                return combined(call_operator(bpy.ops.render.render, call.native_parameters()), request.outcome).map(lambda answer, _: answer)

        with render_scope(scene, call) as ready:
            return ready.bind(answered)


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def render_scope(scene: bpy.types.Scene, call: RenderCall) -> Generator[Outcome[None]]:
    """Holds the layer, camera, and values a call asks for under the native interface lock, and returns every scene it renders to its frame and camera."""
    settings = scene.render
    with ExitStack() as scope, bpy.context.temp_override(scene=scene):

        def entered(layer: Option[bpy.types.ViewLayer]) -> None:
            seq.iter(partial(SceneFrame.preserve, scope))(rendered_scenes(scene))
            temporary(scope, settings, use_lock_interface=True, use_single_layer=layer.is_some() or settings.use_single_layer)
            seq.iter(lambda entry: temporary(scope, entry[0], use=entry[1]))(entry for chosen in layer.to_list() for entry in solo_uses(chosen))
            active = bpy.context.view_layer
            chosen = layer.default_with(lambda: active if active is not None and active.id_data == scene and active.use else next(iter(used(scene)), scene.view_layers[0]))
            scope.enter_context(bpy.context.temp_override(view_layer=chosen))

        camera = call.camera.map(lambda name: ((scene, camera_values(scene, name)),)).default_value(())
        yield completed(held_values(scope, owner, values) for owner, values in (*camera, *call.values)).bind(lambda _: call.selected_layer(scene)).map(entered)


def held_values(scope: ExitStack, owner: RnaOwner, values: Snapshot, /) -> Outcome[None]:
    """Writes values until the scope unwinds, then returns their structs whole, as one write can reset its neighbors."""
    roots = dict.fromkeys(descriptor.path[:1] for descriptor in values.selection(owner))
    formation = (("view_settings",),) if ("display_settings",) in roots else ()

    def write(prior: Snapshot) -> Outcome[None]:
        scope.callback(lambda: unwrap(prior.apply(owner).outcome))
        return values.apply(owner).required(owner)

    return (
        completed(Descriptor.resolve(owner, path, bpy.types.Property) for path in dict.fromkeys((*roots, *formation)))
        .bind(lambda members: Snapshot.capture(owner, Some(members), inactive=True))
        .bind(write)
    )


def camera_values(scene: bpy.types.Scene, name: str, /) -> Snapshot:
    """Scene values rendering every frame through one camera, with the timeline's camera markers unbound."""
    return Snapshot.of(bpy.types.Scene, {("camera",): IdName(name=name), **{("timeline_markers", index, "camera"): None for index in range(len(scene.timeline_markers))}})


def reads_render(node: bpy.types.Node) -> TypeGuard[bpy.types.CompositorNodeRLayers | bpy.types.CompositorNodeCryptomatteV2]:
    """Answers whether a compositor node reads a scene render: a Render Layers node, or a Cryptomatte node sourcing the render."""
    match node:
        case bpy.types.CompositorNodeRLayers() | bpy.types.CompositorNodeCryptomatteV2(source="RENDER"):
            return True
        case _:
            return False


def rendered_scenes(scene: bpy.types.Scene) -> tuple[bpy.types.Scene, ...]:
    """Returns the scene and every scene its compositor renders to read."""

    def read(owner: bpy.types.Scene) -> tuple[bpy.types.Scene, ...]:
        groups = (entry.node_group for entry in owner.compositor_effects if entry.enable_for_render and entry.node_group is not None) if owner.render.use_compositing else ()
        return tuple(source for tree in nested(groups, muted=False) for node in tree.nodes if not node.mute and reads_render(node) and (source := node.scene) is not None)

    return tuple(reachable((scene,), read))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NativeRenderer", "RenderCall", "Renderer", "render_scope"]
