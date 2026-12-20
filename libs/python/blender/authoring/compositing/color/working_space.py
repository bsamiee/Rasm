"""Conversion and scene tracking of compositor entry colors across working-space changes."""

from collections.abc import Generator
from contextlib import contextmanager, nullcontext
from dataclasses import dataclass
from functools import partial
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
import PyOpenColorIO

from rasm.addons.lifecycle.callbacks import DepsgraphHandler, Startup
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.registration.resources import Resource
from rasm.compositing.effects.inputs import interface_input
from rasm.datablocks.evaluation.updates import updated
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.storage import Stored
from rasm.nodes.interfaces.keys import interface_sockets
from rasm.rasters.color.processors import space_processor
from rasm.records.faults import accumulated, Outcome

# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(slots=True)
class PreviousSpace:
    """Session-local previous working colorspace name."""

    name: str | None = None


# --- [SERVICES] -------------------------------------------------------------------------


class WorkingSpace(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Entry color inputs kept in the working space across its changes, each scene stamped with the space its entry colors hold."""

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

            def converted(scene: bpy.types.Scene, cpu: PyOpenColorIO.CPUProcessor) -> Outcome[bool]:
                held = tuple(
                    (owner, numpy.asarray(descriptor.read(owner), dtype=numpy.float32))
                    for entry in scene.compositor_effects
                    for group in option.of_optional(entry.node_group).to_list()
                    for socket in interface_sockets(group)
                    if isinstance(socket, bpy.types.NodeTreeInterfaceSocketColor)
                    for owner in interface_input(entry, socket.identifier).to_option().to_list()
                    for descriptor in Descriptor.resolve(owner, ("value",), bpy.types.FloatProperty).to_option().to_list()
                )

                def recolor(values: numpy.ndarray[tuple[int], numpy.dtype[numpy.float32]]) -> None:
                    cpu.applyRGB(values[:3])

                seq.iter(recolor)(values for _, values in held)
                return accumulated(written(owner, ("value",), tuple(values.tolist())).map(lambda wrote: wrote.is_some()) for owner, values in held).map(any)

            def each(scene: bpy.types.Scene, source: str) -> Outcome[bool]:
                return (
                    Ok(False)
                    if source == target
                    else space_processor(PyOpenColorIO.GetCurrentConfig(), source, target).bind(partial(converted, scene)).bind(lambda wrote: stamp.write(scene, target).map(lambda _: wrote))
                )

            counted = accumulated(start(scene, target).bind(partial(each, scene)) for scene in bpy.data.scenes)
            self.previous[identity].name = target
            return counted.map(lambda wrote: Some("Convert Effect Colors") if any(wrote) else NOTHING)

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
