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

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Startup
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declarations
from rasm.compositing.strips import sequencer_compositor_groups
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.nodes.interfaces.controls import Part, parts
from rasm.nodes.settings.curves import ColorRamp
from rasm.nodes.trees.keys import runtime_properties
from rasm.nodes.trees.links import interface_sockets
from rasm.rasters.color.processors import called, space_processor
from rasm.records.faults import accumulated, completed, converted_value, Outcome
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(slots=True)
class PreviousSpace:
    """Session-local previous working colorspace name."""

    name: str | None = None


class WorkingSpace(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Keep scene effect and sequencer controls in the file's working colorspace."""

    previous: Resource[PreviousSpace] = msgspec.field(default_factory=lambda: Resource(made=lambda _addon: nullcontext(PreviousSpace())))

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Declarations]:
        """Yields the previous-space cell, its startup seed, and the deferred conversion queued when a depsgraph update sees a stale stamp."""
        stamp = RecordProperty.of(addon.manifest.id, "working_space", msgspec.msgpack.Decoder(str))

        def start(scene: bpy.types.Scene, target: str) -> Outcome[str]:
            previous = self.previous[addon]
            return stamp.read(scene).map(lambda found: found.or_else(option.of_optional(previous.name)).default_value(target))

        def recolored() -> Outcome[Option[str]]:
            target = bpy.data.colorspace.working_space
            config = PyOpenColorIO.GetCurrentConfig()
            processor = cache(partial(space_processor, config))

            def converted(scene: bpy.types.Scene, cpu: PyOpenColorIO.CPUProcessor) -> Outcome[bool]:
                entries = ((entry, entry.node_group) for entry in scene.compositor_effects if entry.node_group is not None)
                holders = (
                    partial(runtime_properties, entry, "inputs", socket.identifier)
                    for entry, group in chain(entries, sequencer_compositor_groups(scene))
                    for socket in interface_sockets(group)
                    if isinstance(socket, bpy.types.NodeTreeInterfaceSocketColor)
                )

                def recolor(color: tuple[float, float, float, float]) -> Outcome[tuple[float, ...]]:
                    return called(cpu.applyRGB, scene, color[:3]).map(lambda rgb: (*rgb, color[3]))

                with ExitStack() as rollback:
                    writes = completed(
                        Descriptor
                        .resolve(owner, ("value",), bpy.types.Property)
                        .map(lambda descriptor, owner=owner: descriptor.read(owner))
                        .bind(lambda value: converted_value(tuple[float, float, float, float], owner, value))
                        .bind(recolor)
                        .bind(lambda value: holder().bind(lambda live: write(live, {"value": value}, scope=rollback)).map(bool))
                        for holder in holders
                        for owner in holder().to_option().to_list()
                    )
                    return commit(writes.bind(lambda changed: stamp.write(scene, target).map(lambda _: any(changed))), rollback)

            def each(scene: bpy.types.Scene, source: str) -> Outcome[bool]:
                return Ok(False) if source == target else processor(source, target).bind(partial(converted, scene))

            def remembered(wrote: tuple[bool, ...]) -> Option[str]:
                self.previous[addon].name = target
                return Some("Convert Effect Colors") if any(wrote) else NOTHING

            return accumulated(start(scene, target).bind(partial(each, scene)) for scene in bpy.data.scenes).map(remembered)

        def seeded() -> Outcome[None]:
            self.previous[addon].name = bpy.data.colorspace.working_space
            return Ok(None)

        with addon.scheduler.deferred(recolored) as later:

            def checked(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                target = bpy.data.colorspace.working_space
                return start(scene, target).map(lambda source: None if source == target else later())

            yield self.previous, Startup(seeded), Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.ID,), checked))


# --- [OPERATIONS] -----------------------------------------------------------------------


def converted[T](held: T, source: str, target: str, config: PyOpenColorIO.Config, /) -> Outcome[T]:
    """Converts every color a record or a tuple of records holds, in its controls and its color ramps, between two working spaces.

    Returns:
        The same record with its colors in the target and their opacity kept, or the fault of a space the configuration lacks.
    """

    def recolored(cpu: PyOpenColorIO.CPUProcessor) -> Outcome[T]:
        def color(value: tuple[float, ...]) -> Outcome[tuple[float, ...]]:
            return called(cpu.applyRGB, source, value[:3]).map(lambda rgb: (*rgb, *value[3:]))

        def member(part: Part) -> Outcome[tuple[str, object]]:
            colored = part.socket.filter(lambda socket: socket.base is bpy.types.NodeSocketColor).is_some()
            return (converted_value(tuple[float, ...], part.name, part.value).bind(color) if colored else walked(part.value, part.annotation)).map(lambda value: (part.name, value))

        def walked[V](value: V, annotation: object = None) -> Outcome[V]:
            match value:
                case ColorRamp(stops=stops) as ramp:
                    return accumulated(color(stop.color) for stop in stops).map(
                        lambda colors: msgspec.structs.replace(ramp, stops=tuple(msgspec.structs.replace(stop, color=turned) for stop, turned in zip(stops, colors, strict=True)))
                    )
                case msgspec.Struct() as record:
                    return accumulated(map(member, parts(record, annotation))).map(lambda rows: msgspec.structs.replace(record, **dict(rows)))
                case tuple() as members:
                    return accumulated(map(member, parts(members, annotation))).map(lambda rows: type(members)(item for _, item in rows) if rows else members)
                case _:
                    return Ok(value)

        return walked(held)

    return Ok(held) if source == target else space_processor(config, source, target).bind(recolored)


# --- [COMPOSITION] ----------------------------------------------------------------------

WORKING_SPACE: Final = WorkingSpace()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WORKING_SPACE"]
