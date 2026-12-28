"""Colors that follow the working space of a file, and those whose numbers mean the same in any."""

from collections.abc import Callable, Generator, Iterator, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from dataclasses import dataclass
from functools import cache, partial
from itertools import chain
from typing import Annotated

import bpy
from bpy_extras import anim_utils
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Startup
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.animation.curves import animate, Animation, Keyframes, sample
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.nodes.interfaces.controls import Part, parts
from rasm.nodes.interfaces.sockets import value_types
from rasm.nodes.settings.curves import ColorRamp
from rasm.nodes.trees.keys import GroupUser, KeyedTree
from rasm.nodes.trees.links import interface_sockets
from rasm.rasters.color.processors import called, space_processor
from rasm.records.faults import accumulated, combined, completed, converted_value, Outcome, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------


class Unmanaged(msgspec.Struct, frozen=True):
    """Marks a color, or a record that holds some, whose numbers stay in every working space: amounts per channel, and colors laid on a picture formed for a display."""


type SceneColor = Annotated[tuple[float, float, float, float], bpy.types.NodeSocketColor]
type DisplayColor = Annotated[SceneColor, Unmanaged]


@dataclass(slots=True)
class PreviousSpace:
    """Session-local previous working colorspace name."""

    name: str | None = None


class WorkingSpace(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Keeps the colors that effects of scenes and strips hold in the file's working colorspace. `stays` names the inputs of a group whose numbers it leaves."""

    stays: Callable[[Addon, bpy.types.Scene, GroupUser], Outcome[frozenset[Identifier]]]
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
            processor = cache(partial(space_processor, PyOpenColorIO.GetCurrentConfig()))

            keyed: set[tuple[int, int, str]] = set()

            def entered(
                scene: bpy.types.Scene, cpu: PyOpenColorIO.CPUProcessor, rollback: ExitStack, user: GroupUser, group: bpy.types.NodeTree
            ) -> Outcome[tuple[bool, tuple[tuple[BpyStruct, Animation], ...]]]:
                keys = KeyedTree.of(group, addon.manifest.id)
                shown = (socket for socket in interface_sockets(group) if isinstance(socket, bpy.types.NodeTreeInterfaceSocketColor) or keys.closures.get(socket.identifier) in ColorRamp.closures)
                colors = tuple(socket.identifier for socket in shown if keys.bound(user, socket.identifier).is_ok())

                def turned(kept: frozenset[str]) -> Outcome[tuple[bool, tuple[tuple[BpyStruct, Animation], ...]]]:
                    names = tuple(name for name in colors if name not in kept)
                    found = accumulated(keys.value(user, name).bind(partial(recolor, cpu)).map(lambda value, name=name: (name, value)) for name in names)
                    curves = accumulated(keys.bound(user, name).bind(partial(recolored_keyframes, scene, cpu, keyed)) for name in names)
                    return combined(found, curves).bind(lambda values, rows: keys.write(user, dict(values), scope=rollback).map(lambda wrote: (wrote, tuple(chain.from_iterable(rows)))))

                return self.stays(addon, scene, user).map(lambda names: frozenset(map(keys.native, names))).bind(turned)

            def each(scene: bpy.types.Scene, source: str) -> Outcome[bool]:
                if source == target:
                    return Ok(False)
                with ExitStack() as rollback:
                    writes = processor(source, target).bind(lambda cpu: completed(entered(scene, cpu, rollback, user, group) for user in group_users(scene) if (group := user.node_group) is not None))
                    changed = writes.bind(lambda rows: animate(chain.from_iterable(curves for _, curves in rows)).map(lambda moved: moved or any(wrote for wrote, _ in rows)))
                    return commit(changed.bind(lambda any_changed: stamp.write(scene, target).map(lambda _: any_changed)), rollback)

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


def group_users(holder: bpy.types.Scene | bpy.types.Strip, /) -> tuple[GroupUser, ...]:
    """Returns everything that runs a compositor group in a scene, its effects first and then its strips, those inside meta strips as well, or on one strip, itself ahead of its modifiers."""
    match holder:
        case bpy.types.Scene(compositor_effects=effects, sequence_editor=editor):
            return (*effects, *(user for strip in (() if editor is None else editor.strips_all) for user in group_users(strip)))
        case _:
            own = (holder,) if isinstance(holder, bpy.types.CompositorStrip) else ()
            return (*own, *(modifier for modifier in holder.modifiers if isinstance(modifier, bpy.types.SequencerCompositorModifierData)))


def converted[T](held: T, source: str, target: str, config: PyOpenColorIO.Config, /) -> Outcome[T]:
    """Converts every color a record, or a tuple or mapping of records, holds between two working spaces, its color ramps included, except those marked `Unmanaged`.

    Returns:
        The same record with its colors in the target and their opacity kept, or the fault of a space the configuration lacks.
    """

    def walked(cpu: PyOpenColorIO.CPUProcessor, value: object, annotation: object = None) -> Outcome[object]:
        def member(part: Part) -> Outcome[tuple[str, object]]:
            colored = isinstance(part.value, ColorRamp) or (part.socket is not None and part.socket.base is bpy.types.NodeSocketColor)
            found: Outcome[object] = Ok(part.value) if keeps_numbers(part) else recolor(cpu, part.value) if colored else walked(cpu, part.value, part.annotation)
            return found.map(lambda turned: (part.name, turned))

        rows = accumulated(map(member, parts(value, annotation))).map(dict[str, object])
        match value:
            case Mapping() as held:
                return accumulated(walked(cpu, inner).map(lambda turned, key=key: (key, turned)) for key, inner in held.items()).map(dict[object, object])
            case msgspec.Struct() as record:
                return rows.map(lambda changes: msgspec.structs.replace(record, **changes))
            case tuple(members):
                return rows.map(lambda changes: type(members)(changes.values()) if changes else members)
            case _:
                return Ok(value)

    return Ok(held) if source == target else space_processor(config, source, target).bind(lambda cpu: walked(cpu, held)).bind(partial(typed, type(held), target))


def recolor(cpu: PyOpenColorIO.CPUProcessor, value: object, /) -> Outcome[ColorRamp | tuple[float, ...]]:
    """Converts a color or every stop of a color ramp, and keeps its opacity."""

    def turned(color: tuple[float, ...]) -> Outcome[tuple[float, ...]]:
        return called(cpu.applyRGB, color, color[:3]).map(lambda rgb: (*rgb, *color[3:]))

    match value:
        case ColorRamp(stops=stops) as ramp:
            return accumulated(turned(stop.color) for stop in stops).map(
                lambda colors: msgspec.structs.replace(ramp, stops=tuple(msgspec.structs.replace(stop, color=color) for stop, color in zip(stops, colors, strict=True)))
            )
        case _:
            return converted_value(tuple[float, ...], cpu, value).bind(turned)


def recolored_keyframes(scene: bpy.types.Scene, cpu: PyOpenColorIO.CPUProcessor, done: set[tuple[int, int, str]], holder: BpyStruct, /) -> Outcome[tuple[tuple[BpyStruct, Animation], ...]]:
    """Returns the keyframes of a color converted, on every channel wherever one has a key, as each channel then depends on all three.

    Easing and handles stay with their keys. A driver computes its own numbers and stays. `done` holds what an action several scenes share had converted already.
    """
    data = scene.animation_data
    bag = None if data is None else anim_utils.animdata_get_channelbag_for_assigned_slot(data)
    if data is None or data.action is None or bag is None:
        return Ok(())
    path = holder.path_from_id("value")
    curves = tuple(curve for curve in bag.fcurves if curve.data_path == path and curve.array_index < 3)
    place = data.action.session_uid, data.action_slot_handle, path
    if not curves or place in done:
        return Ok(())
    done.add(place)
    frames = numpy.unique(numpy.concatenate(tuple(numpy.asarray([point.co[0] for point in curve.keyframe_points]) for curve in curves)))

    def turned(rows: NDArray[numpy.float64]) -> tuple[tuple[BpyStruct, Animation], ...]:
        colors = numpy.ascontiguousarray(rows[:, :3], dtype=numpy.float32)
        cpu.applyRGB(colors)
        return tuple((holder, Animation(path=f"value[{channel}]", source=Keyframes(frames=frames.tolist(), values=colors[:, channel].tolist()))) for channel in range(3))

    return sample(holder, "value", frames).map(turned)


def unmanaged(held: object, /, *path: object, annotation: object = None) -> Iterator[Identifier]:
    """Returns the key of every control of a record marked `Unmanaged`, itself or by what holds it, under a path."""
    return (
        key
        for part in parts(held, annotation)
        for key in ((name for name, _ in part.controls(*path)) if keeps_numbers(part) else unmanaged(part.value, *path, part.name, annotation=part.annotation) if part.socket is None else ())
    )


def keeps_numbers(part: Part, /) -> bool:
    return any(entry is Unmanaged for _, metadata in value_types(part.annotation) for entry in metadata)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DisplayColor", "SceneColor", "Unmanaged"]
