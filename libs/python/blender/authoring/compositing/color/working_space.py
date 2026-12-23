"""Conversion and scene tracking of compositor entry colors across working-space changes."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack, nullcontext
from dataclasses import dataclass
from functools import cache, partial
from itertools import chain
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.lifecycle.callbacks import DepsgraphHandler, Startup
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.registration.resources import Resource
from rasm.compositing.effects.inputs import interface_input, read_value
from rasm.compositing.sequencer.strips import sequencer_compositor_groups
from rasm.datablocks.evaluation.updates import updated
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.rna.values import converted_value
from rasm.datablocks.snapshots.storage import Stored
from rasm.nodes.interfaces.sockets import interface_sockets
from rasm.nodes.trees.writes import written_member
from rasm.rasters.color.processors import called, space_processor
from rasm.records.faults import accumulated, completed, Outcome

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(slots=True)
class PreviousSpace:
    """Session-local previous working colorspace name."""

    name: str | None = None


class WorkingSpace(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Keep scene effect and sequencer controls in the file's working colorspace."""

    previous: Resource[PreviousSpace] = msgspec.field(default_factory=lambda: Resource(made=lambda _identity: nullcontext(PreviousSpace())))

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Yields the previous-space cell, its startup seed, and the deferred conversion queued when a depsgraph update sees a stale stamp."""
        stamp = Stored.keyed(identity.manifest.id, "working_space", msgspec.msgpack.Decoder(str))

        def start(scene: bpy.types.Scene, target: str) -> Outcome[str]:
            previous = self.previous[identity]
            return stamp.read(scene).map(lambda found: found.or_else(option.of_optional(previous.name)).default_value(target))

        def recolored() -> Outcome[Option[str]]:
            target = bpy.data.colorspace.working_space
            config = PyOpenColorIO.GetCurrentConfig()
            processor = cache(partial(space_processor, config))

            def converted(scene: bpy.types.Scene, cpu: PyOpenColorIO.CPUProcessor) -> Outcome[bool]:
                entries = ((entry, entry.node_group) for entry in scene.compositor_effects if entry.node_group is not None)
                holders = (
                    partial(interface_input, entry, socket.identifier)
                    for entry, group in chain(entries, sequencer_compositor_groups(scene))
                    for socket in interface_sockets(group)
                    if isinstance(socket, bpy.types.NodeTreeInterfaceSocketColor)
                )

                def recolor(color: tuple[float, float, float, float]) -> Outcome[tuple[float, ...]]:
                    return called(cpu.applyRGB, scene, color[:3]).map(lambda rgb: (*rgb, color[3]))

                with ExitStack() as rollback:
                    writes = completed(
                        read_value(owner)
                        .bind(lambda value: converted_value(value, tuple[float, float, float, float], owner))
                        .bind(recolor)
                        .bind(lambda value: written_member(rollback, holder, ("value",), value))
                        for holder in holders
                        for owner in holder().to_option().to_list()
                    )
                    return retained(writes.bind(lambda changed: stamp.write(scene, target).map(lambda _: any(changed))), rollback)

            def each(scene: bpy.types.Scene, source: str) -> Outcome[bool]:
                return Ok(False) if source == target else processor(source, target).bind(partial(converted, scene))

            def remembered(wrote: tuple[bool, ...]) -> Option[str]:
                self.previous[identity].name = target
                return Some("Convert Effect Colors") if any(wrote) else NOTHING

            return accumulated(start(scene, target).bind(partial(each, scene)) for scene in bpy.data.scenes).map(remembered)

        def seeded() -> Outcome[None]:
            self.previous[identity].name = bpy.data.colorspace.working_space
            return Ok(None)

        with identity.scheduler.deferred(recolored) as later:

            def checked(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                target = bpy.data.colorspace.working_space
                return start(scene, target).map(lambda source: None if source == target else later())

            yield self.previous, Startup(body=seeded), DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.ID,), checked))


# --- [COMPOSITION] ----------------------------------------------------------------------

WORKING_SPACE: Final = WorkingSpace()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WORKING_SPACE"]
