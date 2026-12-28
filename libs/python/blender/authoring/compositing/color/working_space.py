"""Colors that follow the working space of a file, and those whose numbers mean the same in any."""

from collections.abc import Callable, Generator, Iterator, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from dataclasses import dataclass
from functools import cache, partial
from itertools import chain, starmap
from typing import Annotated

import bpy
from bpy_extras import anim_utils
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Startup
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.animation import animate, Animation, Keyframes, sample
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.nodes.interfaces.controls import Part, parts
from rasm.nodes.interfaces.sockets import value_types
from rasm.nodes.settings.curves import ColorRamp
from rasm.nodes.trees.editing import group_tree
from rasm.nodes.trees.keys import GroupUser, KeyedTree
from rasm.nodes.trees.links import interface_sockets
from rasm.rasters.color.processors import called, space_processor
from rasm.records.faults import accumulated, combined, completed, converted_value, Outcome, typed
from rasm.records.fields import Identifier
from rasm.records.iterables import reachable
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------


class Unmanaged(msgspec.Struct, frozen=True):
    """Marks a color, or a record that holds some, whose numbers stay in every working space: amounts per channel, and colors laid on a picture formed for a display."""


type SceneColor = Annotated[tuple[float, float, float, float], bpy.types.NodeSocketColor]
type DisplayColor = Annotated[SceneColor, Unmanaged]
type ColorUser = GroupUser | bpy.types.Node
type Recolored = tuple[bool, tuple[tuple[BpyStruct, Animation], ...]]


@dataclass(slots=True)
class PreviousSpace:
    """Session-local previous working colorspace name."""

    name: str | None = None


class WorkingSpace(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Keeps the colors that effects of scenes and strips hold in the file's working colorspace.

    `users` returns everything in a scene that gives a group its inputs, each with the keys of those whose numbers stay, and the nodes a layer takes its picture from.
    Blender converts the colors on a node itself, but neither their keyframes nor a color ramp, and those that stay as well. On a node the first two are converted here,
    and the last get their numbers back. Scenes that have a group or an action in common, as a copy of one has at first, are converted together or not at all.
    """

    users: Callable[[Addon, bpy.types.Scene], Outcome[Mapping[ColorUser, frozenset[Identifier]]]]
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
            sources = tuple((scene, start(scene, target)) for scene in bpy.data.scenes)
            stale = {scene: source for scene, found in sources for source in found.to_option().to_list() if source != target}
            held = {scene: held_blocks(scene) for scene in stale}
            joined = dict.fromkeys(frozenset(reachable((scene,), lambda scene: (other for other, blocks in held.items() if not blocks.isdisjoint(held[scene])))) for scene in stale)
            turned = accumulated(self._turned(addon, {scene: source for scene, source in stale.items() if scene in scenes}, target, stamp) for scenes in joined)

            def remembered(wrote: tuple[bool, ...], _: tuple[str, ...]) -> Option[str]:
                self.previous[addon].name = target
                return Some("Convert Effect Colors") if any(wrote) else NOTHING

            return combined(turned, accumulated(found for _, found in sources)).map(remembered)

        def seeded() -> Outcome[None]:
            self.previous[addon].name = bpy.data.colorspace.working_space
            return Ok(None)

        with addon.scheduler.deferred(recolored) as later:

            def checked(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                target = bpy.data.colorspace.working_space
                return start(scene, target).map(lambda source: None if source == target else later())

            yield self.previous, Startup(seeded), Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.ID,), checked))

    def _turned(self, addon: Addon, scenes: Mapping[bpy.types.Scene, str], target: str, stamp: RecordProperty[str], /) -> Outcome[bool]:
        """Converts the colors of scenes from the space each is in, one they share once, and stamps the scenes with the new one, or leaves all of them as they were."""
        processor, done = cache(partial(space_processor, PyOpenColorIO.GetCurrentConfig())), set[object]()

        with ExitStack() as rollback:

            def entered(forward: PyOpenColorIO.CPUProcessor, back: PyOpenColorIO.CPUProcessor, user: ColorUser, kept: frozenset[Identifier]) -> Outcome[Recolored]:
                keyframes = partial(recolored_keyframes, forward, done)

                def grouped(keys: KeyedTree) -> Outcome[Recolored]:
                    stays, given = frozenset(map(keys.native, kept)), partial(filter, lambda name: keys.bound(user, name).is_ok())
                    colors = tuple(given(socket.identifier for socket in interface_sockets(keys.tree) if isinstance(socket, bpy.types.NodeTreeInterfaceSocketColor)))
                    ramps = given(name for name, kind in keys.closures.items() if kind in ColorRamp.closures and name not in stays)
                    moving, staying = tuple(name for name in colors if name not in stays), tuple(name for name in colors if name in stays)
                    turns = dict.fromkeys(ramps, forward) | (dict.fromkeys(staying, back) if isinstance(user, bpy.types.Node) else dict.fromkeys(moving, forward))
                    found = accumulated(keys.value(user, name).bind(partial(recolor, cpu)).map(lambda value, name=name: (name, value)) for name, cpu in turns.items())
                    curves = accumulated(keys.bound(user, name).bind(keyframes) for name in moving)
                    return combined(found, curves).bind(lambda values, rows: keys.write(user, dict(values), scope=rollback).map(lambda wrote: (wrote, tuple(chain.from_iterable(rows)))))

                if isinstance(user, bpy.types.Node) and group_tree(user).is_none():
                    sockets = (socket for socket in (*user.inputs, *user.outputs) if isinstance(socket, bpy.types.NodeSocketColor))
                    return accumulated(map(keyframes, sockets)).map(lambda rows: (False, tuple(chain.from_iterable(rows))))
                return KeyedTree.used_by(user, addon.manifest.id).bind(grouped)

            def written(scene: bpy.types.Scene, source: str) -> Outcome[tuple[Recolored, ...]]:
                def each(forward: PyOpenColorIO.CPUProcessor, back: PyOpenColorIO.CPUProcessor, users: Mapping[ColorUser, frozenset[Identifier]]) -> Outcome[tuple[Recolored, ...]]:
                    fresh = {user: kept for user, kept in users.items() if user not in done}
                    done.update(fresh)
                    return completed(entered(forward, back, user, kept) for user, kept in fresh.items())

                return combined(processor(source, target), processor(target, source), self.users(addon, scene)).bind(each)

            def stamped(rows: tuple[tuple[Recolored, ...], ...]) -> Outcome[bool]:
                seq.iter(lambda row: rollback.callback(stamp.write, *row))(scenes.items())
                turned = tuple(chain.from_iterable(rows))
                marked = accumulated(stamp.write(scene, target) for scene in scenes)
                return marked.bind(lambda _: animate(chain.from_iterable(curves for _, curves in turned))).map(lambda moved: moved or any(wrote for wrote, _ in turned))

            return commit(completed(starmap(written, scenes.items())).bind(stamped), rollback)


# --- [OPERATIONS] -----------------------------------------------------------------------


def group_users(holder: bpy.types.Scene | bpy.types.Strip, /) -> tuple[GroupUser, ...]:
    """Returns everything that runs a compositor group in a scene, its effects first and then its strips, those inside meta strips as well, or on one strip, itself ahead of its modifiers."""
    match holder:
        case bpy.types.Scene(compositor_effects=effects, sequence_editor=editor):
            return (*effects, *(user for strip in (() if editor is None else editor.strips_all) for user in group_users(strip)))
        case _:
            own = (holder,) if isinstance(holder, bpy.types.CompositorStrip) else ()
            return (*own, *(modifier for modifier in holder.modifiers if isinstance(modifier, bpy.types.SequencerCompositorModifierData)))


def held_blocks(scene: bpy.types.Scene, /) -> frozenset[bpy.types.ID]:
    """Returns what of the colors of a scene another one can have too: the groups its effects and strips run, whose nodes hold some, and the actions on those and on the scene."""
    groups = tuple(user.node_group for user in group_users(scene) if user.node_group is not None)
    actions = (data.action for owner in (scene, *groups) if (data := owner.animation_data) is not None)
    return frozenset((*groups, *(action for action in actions if action is not None)))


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


def recolored_keyframes(cpu: PyOpenColorIO.CPUProcessor, done: set[object], holder: BpyStruct, /) -> Outcome[tuple[tuple[BpyStruct, Animation], ...]]:
    """Returns the keyframes of a color converted, on every channel wherever one has a key, as each channel then depends on all three.

    Easing and handles stay with their keys. A driver computes its own numbers and stays. `done` holds what an action several scenes share had converted already.
    """
    owner, member = holder.id_data, "default_value" if isinstance(holder, bpy.types.NodeSocket) else "value"
    data = owner.animation_data if isinstance(owner, bpy.types.Scene | bpy.types.NodeTree) else None
    bag = None if data is None else anim_utils.animdata_get_channelbag_for_assigned_slot(data)
    if data is None or data.action is None or bag is None:
        return Ok(())
    path = holder.path_from_id(member)
    curves = tuple(curve for curve in bag.fcurves if curve.data_path == path and curve.array_index < 3)
    place = data.action.session_uid, data.action_slot_handle, path
    if not curves or place in done:
        return Ok(())
    done.add(place)
    frames = numpy.unique(numpy.concatenate(tuple(numpy.asarray([point.co[0] for point in curve.keyframe_points]) for curve in curves)))

    def turned(rows: NDArray[numpy.float64]) -> tuple[tuple[BpyStruct, Animation], ...]:
        colors = numpy.ascontiguousarray(rows[:, :3], dtype=numpy.float32)
        cpu.applyRGB(colors)
        return tuple((holder, Animation(path=f"{member}[{channel}]", source=Keyframes(frames=frames.tolist(), values=colors[:, channel].tolist()))) for channel in range(3))

    return sample(holder, member, frames).map(turned)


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
