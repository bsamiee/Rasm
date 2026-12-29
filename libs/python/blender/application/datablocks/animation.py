"""Keyframes, drivers, F-curve modifiers and strips: on any member a data path names, copied, cleared and sampled."""

from collections.abc import Callable, Iterable, Mapping, Sequence
from contextlib import ExitStack
from functools import cache, partial
from itertools import chain, starmap, takewhile
import math
from types import MappingProxyType
from typing import Final, Self, TYPE_CHECKING

import bpy
from bpy_extras import anim_utils
from expression import Error, identity, Ok, try_downcast
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import copy_id
from rasm.datablocks.rna.contents import anchor
from rasm.datablocks.rna.descriptors import CustomProperty, Descriptor, member_at, member_values
from rasm.datablocks.rna.paths import beneath, joined
from rasm.datablocks.rna.structs import BpyStruct, RnaOwner
from rasm.datablocks.rna.values import DTYPES, float_bounds, Value
from rasm.datablocks.rna.writes import StackEntry, write
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, present, Reason, typed
from rasm.records.iterables import grouped, reachable
from rasm.records.transactions import commit, unwrap

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

KEYFRAME: Final = tuple(prop.identifier for prop in bpy.types.Keyframe.bl_rna.properties if type(prop) in DTYPES and prop.identifier != "co_ui")
"""Members Blender stores for a key, the frame and value among them."""

# --- [TYPES] ----------------------------------------------------------------------------

type _Edit = tuple[str, tuple[int, ...], Animation]


class Keyframes(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Value at each frame, or a row of values at each frame for a path that names a whole array.

    Keys at other frames go, or stay when `replace` is false. Keys already at these frames keep their handles and easing. `interpolation` applies to these frames alone, and `None` leaves it to Blender.
    """

    frames: Sequence[float] | NDArray[numpy.float32 | numpy.float64]
    values: Sequence[float] | Sequence[Sequence[float]] | NDArray[numpy.float32 | numpy.float64]
    interpolation: "rna_enums.BeztripleInterpolationModeItems | None" = None
    replace: bool = True


class Driver(msgspec.Struct, frozen=True, kw_only=True):
    """Driver members and one member mapping per variable in native order."""

    values: Mapping[str, Value] = MappingProxyType({})
    variables: tuple[Mapping[str, Value], ...] = ()


class Animation(msgspec.Struct, frozen=True, kw_only=True):
    """Keys or a driver for the member a data path names, the text of "Copy Data Path".

    The path starts at the struct it is given with. It can name a custom property (`["phase"]`), one element of an array (`location[2]`) or a member of an embedded node tree.
    `values` sets members of the F-curve itself, as `{"extrapolation": "LINEAR"}`. `modifiers` replaces its modifiers, and `None` leaves them.
    """

    path: str
    source: Keyframes | Driver
    values: Mapping[str, Value] = MappingProxyType({})
    modifiers: tuple[StackEntry["rna_enums.FmodifierTypeItems"], ...] | None = None


class _Numbers(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What a numeric member holds, with one channel for each element it stands for.

    `place` is the data-block and the path its F-curves name, `None` where Blender animates nothing.
    """

    place: tuple[bpy.types.ID, str] | None
    channels: tuple[int, ...]
    values: NDArray[numpy.bool_ | numpy.int64 | numpy.float64]
    limits: tuple[float, float]
    whole: bool

    @classmethod
    def of(cls, root: BpyStruct, path: str, /) -> Outcome[Self]:
        """Reads the member at a data path from a struct, through a pointer into another data-block when the path leads there."""

        def read(at: tuple[RnaOwner, Descriptor | CustomProperty]) -> Self | None:
            holder, member = at
            if isinstance(member, Descriptor) and type(member.prop) not in DTYPES:
                return None
            match member, member.live(holder):
                case Descriptor(prop=bpy.types.EnumProperty(enum_items=items)), str(identifier) if identifier in items:
                    held = numpy.asarray(items[identifier].value)
                case _, value:
                    held = numpy.asarray(value)
            if held.dtype.kind not in "bif":
                return None
            (block, base), index = anchor(holder), member.array_index.to_optional()
            return cls(
                place=(block, joined(base, member.identifier)) if isinstance(block, bpy.types.ID) and (isinstance(member, CustomProperty) or member.prop.is_animatable) else None,
                channels=tuple(range(held.size)) if index is None else (index,),
                values=held.reshape(-1),
                limits=_limits(holder, member),
                whole=held.ndim > 0,
            )

        return present(root, path, member_at(root, path)).bind(lambda at: present(root, path, read(at)))

    def stored(self, evaluated: NDArray[numpy.float32], /) -> NDArray[numpy.float64]:
        """Returns what the member holds once Blender writes an evaluated curve to it."""
        match self.values.dtype.kind:
            case "b":
                return numpy.asarray(evaluated > numpy.float32(1) - numpy.spacing(numpy.float32(1)), dtype=numpy.float64)
            case "i":
                return numpy.trunc(evaluated.astype(numpy.float64)).clip(*self.limits)
            case _:
                return evaluated.astype(numpy.float64).clip(*self.limits)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _limits(holder: RnaOwner, member: Descriptor | CustomProperty, /) -> tuple[float, float]:
    match member:
        case Descriptor(prop=bpy.types.IntProperty() as integer):
            return integer.hard_min, integer.hard_max
        case Descriptor(prop=bpy.types.FloatProperty() as real):
            return float_bounds(holder, real)
        case CustomProperty(key=key) if isinstance(holder, bpy.types.bpy_struct) and (interface := holder.id_properties_ui(key)) is not None:
            stated = interface.as_dict()
            return stated.get("min", -math.inf), stated.get("max", math.inf)
        case _:
            return -math.inf, math.inf


# --- [EDITING]


def animate(channels: Iterable[tuple[BpyStruct, Animation]], /, *, slot: bpy.types.ActionSlot | None = None) -> Outcome[bool]:
    """Keys and drives members together, in the slot given or the one each data-block uses, made when it has none.

    Returns:
        Whether anything changed. Paths that name nothing are faults before the first edit. A fault removes the F-curves this call made and gives the others their keys back.
    """

    def placed(owner: BpyStruct, edit: Animation) -> Outcome[tuple[tuple[bpy.types.ID, bool], _Edit]]:
        def addressed(member: _Numbers) -> Outcome[tuple[tuple[bpy.types.ID, bool], _Edit]]:
            return present(owner, f"animatable {edit.path}", member.place).map(lambda at: ((at[0], isinstance(edit.source, Driver)), (at[1], member.channels, edit)))

        return _Numbers.of(owner, edit.path).bind(addressed)

    def edited(rows: tuple[tuple[tuple[bpy.types.ID, bool], _Edit], ...]) -> Outcome[bool]:
        with ExitStack() as rollback:
            changes = (bpy_call(block, _edited, rollback, block, slot, held, driven=driven).bind(identity) for (block, driven), held in grouped(rows).items())
            return commit(accumulated(changes).map(any), rollback)

    return accumulated(starmap(placed, channels)).bind(edited)


def _edited(rollback: ExitStack, owner: bpy.types.ID, slot: bpy.types.ActionSlot | None, rows: tuple[_Edit, ...], /, *, driven: bool) -> Outcome[bool]:
    first, channels, _ = rows[0]
    if driven and slot is not None:
        return Error(Fault.of(BlenderReason.REFUSED, owner, TypeError(slot, Driver), member=first))
    curves, created = (animation_data(owner, rollback).drivers, False) if driven else _key_curves(rollback, owner, slot)
    found = (curves.find(first, index=channels[0]),) if len(rows) == len(channels) == 1 else curves
    live = {(curve.data_path, curve.array_index): curve for curve in found if curve is not None}

    def written(path: str, index: int, edit: Animation, update: Callable[[bpy.types.FCurve], Outcome[bool]]) -> Outcome[bool]:
        address, modifiers = (path, index), edit.modifiers
        curve = live.get(address)
        made = curve is None
        if curve is None:
            curve = live[address] = curves.new(path, index=index)
            rollback.callback(lambda: curves.remove(curve))
        steps: tuple[Callable[[], Outcome[bool]], ...] = (
            partial(update, curve),
            lambda: Ok(False) if modifiers is None else _modified(curve, modifiers),
            lambda: write(curve, edit.values, scope=rollback).map(bool),
        )
        return completed(step() for step in steps).map(lambda changes: made or any(changes))

    def changed(path: str, channels: tuple[int, ...], edit: Animation) -> Iterable[Outcome[bool]]:
        source = edit.source
        if isinstance(source, Driver):
            return (written(path, index, edit, partial(_driven, source)) for index in channels)
        with numpy.errstate(over="ignore"):
            times = numpy.asarray(source.frames, dtype=numpy.float32)
            table = numpy.asarray(source.values, dtype=numpy.float32).reshape(len(times), len(channels))
        if not (numpy.isfinite(times).all() and numpy.isfinite(table).all()):
            return (Error(Fault.of(Reason.OUTSIDE, owner, path, member="finite frames and values")),)
        wanted, last = numpy.unique(times[::-1], return_index=True)
        return (written(path, index, edit, partial(_keyed, rollback, owner, source, wanted, heights)) for index, heights in zip(channels, table[::-1][last].T, strict=True))

    return accumulated(chain.from_iterable(starmap(changed, rows))).map(lambda changes: created or any(changes))


def _keyed(rollback: ExitStack, owner: bpy.types.ID, source: Keyframes, wanted: NDArray[numpy.float32], heights: NDArray[numpy.float32], curve: bpy.types.FCurve, /) -> Outcome[bool]:
    """Gives a curve its keys in one pass, at the precision Blender stores. A key that stays keeps all it holds, and its handles move with it."""
    if curve.sampled_points:
        return Error(Fault.of(Reason.UNMET, curve, member=curve.convert_to_keyframes.__name__))
    held = {name: member_values(curve, "keyframe_points", name) for name in KEYFRAME}
    frames = held["co"][:, 0]
    place = numpy.searchsorted(wanted, frames)
    matched = numpy.append(wanted, numpy.float32(numpy.nan))[place] == frames
    latest = numpy.ones(len(frames), dtype=numpy.bool_)
    latest[:-1] = frames[:-1] != frames[1:]
    kept = numpy.where(matched, latest, not source.replace)
    selected = place[matched & latest]
    added = numpy.ones(len(wanted), dtype=numpy.bool_)
    added[selected] = False

    keys = {name: values[kept] for name, values in held.items()}
    moving = matched[kept]
    targets = heights[selected]
    delta = targets - keys["co"][moving, 1]
    for handle in ("handle_left", "handle_right"):
        keys[handle][moving, 1] += delta
    keys["co"][moving, 1] = targets
    fresh: dict[str, NDArray[numpy.float32 | numpy.int32]] = {"co": numpy.column_stack((wanted[added], heights[added]))}
    if source.interpolation is not None:
        kind = Descriptor.of(bpy.types.Keyframe, "interpolation", bpy.types.EnumProperty).prop.enum_items[source.interpolation].value
        fresh["interpolation"] = numpy.full(int(added.sum()), kind, dtype=numpy.int32)
        keys["interpolation"][moving] = kind
    if kept.all() and not added.any() and all(numpy.array_equal(keys[name], held[name]) for name in KEYFRAME):
        return Ok(False)

    points = curve.keyframe_points

    def put(rows: Mapping[str, NDArray[numpy.float32 | numpy.int32 | numpy.bool_]], extra: Mapping[str, NDArray[numpy.float32 | numpy.int32]] | None = None) -> None:
        count = len(rows["co"])
        points.clear()
        points.add(count + (len(extra["co"]) if extra is not None else 0))
        for name, values in rows.items():
            whole = values
            if extra is not None:
                whole = numpy.concatenate((values, extra[name] if name in extra else member_values(curve, "keyframe_points", name)[count:]))
            points.foreach_set(name, whole.reshape(-1))
        curve.update_autoflags(owner)
        curve.update()

    rollback.callback(put, held)
    put(keys, fresh if added.any() else None)
    return Ok(True)


def _driven(source: Driver, curve: bpy.types.FCurve, /) -> Outcome[bool]:
    def reconciled(driver: bpy.types.Driver) -> Outcome[bool]:
        variables = driver.variables
        steps: tuple[Callable[[], Outcome[bool]], ...] = (
            lambda: write(driver, source.values).map(bool),
            lambda: _reconciled(
                variables, source.variables, lambda live, row: row.get("name", live.name) == live.name, lambda _: Ok(variables.new()), lambda item, row: write(item, row).map(bool), variables.remove
            ),
        )
        return completed(step() for step in steps).map(any)

    return present(curve, "driver", curve.driver).bind(reconciled)


def _modified(curve: bpy.types.FCurve, desired: tuple[StackEntry["rna_enums.FmodifierTypeItems"], ...], /) -> Outcome[bool]:
    return _reconciled(
        curve.modifiers,
        desired,
        lambda modifier, row: modifier.type == row.kind,
        lambda row: present(curve.modifiers, row.kind, curve.modifiers.new(row.kind)),
        lambda modifier, row: write(modifier, row.values).map(bool),
        curve.modifiers.remove,
    )


def _reconciled[R, T](
    held: Iterable[T], desired: tuple[R, ...], matches: Callable[[T, R], bool], create: Callable[[R], Outcome[T]], update: Callable[[T, R], Outcome[bool]], remove: Callable[[T], None], /
) -> Outcome[bool]:
    live = tuple(held)
    keep = sum(1 for _ in takewhile(lambda pair: matches(*pair), zip(live, desired)))
    seq.iter(remove)(live[keep:])
    added = (create(row).bind(lambda item, row=row: update(item, row)) for row in desired[keep:])
    return accumulated((*map(update, live[:keep], desired), *added)).map(lambda changes: keep != len(live) or keep != len(desired) or any(changes))


# --- [COPIES]


def copy_animation(source: BpyStruct, target: BpyStruct, /) -> Outcome[int]:
    """Puts the animation of a struct and of everything it holds on another struct of its type, in this data-block or another, in place of the animation there.

    A whole data-block also hands over its tracks. It shares an action linked from a library and the actions of its strips, and copies a local action of its own.

    Returns:
        How many F-curves, drivers and strips it copied. A copied driver still reads what the first one reads. A fault leaves the target's own animation as it was.
    """

    def copied(origin: tuple[bpy.types.ID, str], place: tuple[bpy.types.ID, str]) -> Outcome[int]:
        (holder, base), (block, prefix) = origin, place
        whole = None if base or prefix else held_data(holder)
        keys, drivers = (tuple((curve, joined(prefix, rest)) for curve, rest in _beneath(curves, base)) for curves in (held_curves(holder) if whole is None else None, held_drivers(holder)))

        def duplicated(rollback: ExitStack) -> int:
            def key(curves: bpy.types.ActionChannelbagFCurves, curve: bpy.types.FCurve, path: str) -> tuple[bpy.types.FCurve, str]:
                copy = curves.new_from_fcurve(curve, data_path=_staged(path))
                rollback.callback(curves.remove, copy)
                return copy, path

            def drive(curves: bpy.types.AnimDataDrivers, curve: bpy.types.FCurve, path: str) -> tuple[bpy.types.FCurve, str]:
                if (copy := curves.from_existing(src_driver=curve)) is None:
                    raise TypeError(curve)
                rollback.callback(curves.remove, copy)
                copy.data_path = _staged(path)
                return copy, path

            keyed = _key_curves(rollback, block, None)[0] if keys else held_curves(block) if whole is None else None
            driven = animation_data(block, rollback).drivers if drivers else held_drivers(block)
            replaced = tuple((curves, tuple(curve for curve, _ in _beneath(curves, prefix))) for curves in (keyed, driven) if curves is not None)
            made = (*(key(keyed, *row) for row in keys if keyed is not None), *(drive(driven, *row) for row in drivers if driven is not None))
            handed = 0 if whole is None else _handed(rollback, whole, block)
            for curves, chosen in replaced:
                _removed(curves, chosen)
            seq.iter(lambda row: setattr(row[0], "data_path", row[1]))(made)
            return len(made) + handed

        with ExitStack() as rollback:
            return commit(bpy_call(target, duplicated, rollback), rollback)

    return combined(_anchor(source), _anchor(target)).bind(copied)


def _handed(rollback: ExitStack, source: bpy.types.AnimData, owner: bpy.types.ID, /) -> int:
    """Gives a data-block the action and tracks of another in place of its own. A track its library gives an override is muted, as Blender builds it again."""
    data, action = animation_data(owner, rollback), source.action
    former, handle, tracks = data.action, data.action_slot_handle, tuple(data.nla_tracks)

    def restore() -> None:
        data.action, data.action_slot_handle = former, handle

    rollback.callback(restore)
    data.action = action if action is None or action.library is not None else copied_action(rollback, action)
    data.action_slot_handle = source.action_slot_handle
    for track in source.nla_tracks:
        made = data.nla_tracks.new()
        rollback.callback(data.nla_tracks.remove, made)
        made.name, made.mute, made.lock = track.name, track.mute, track.lock
        for strip in track.strips:
            if strip.action is None or len(strip.fcurves):
                raise TypeError(strip)
            placed = made.strips.new(strip.name, math.floor(strip.frame_start), strip.action)
            unwrap(write(placed, {held.member: value for held in Descriptor.saved(strip) if held.valued() for value in held.restorable(strip).to_list()}))
    for track in tracks:
        if track.is_override_data:
            track.mute = True
        else:
            data.nla_tracks.remove(track)
    curves = held_curves(owner)
    return (0 if curves is None else len(curves)) + sum(len(track.strips) for track in source.nla_tracks)


# --- [REMOVAL]


def clear_animation(owner: BpyStruct, paths: Iterable[str] | None = None, /, *, slot: bpy.types.ActionSlot | None = None, drivers: bool = True, shared: bool = True) -> Outcome[int]:
    """Removes the F-curves and drivers of the named members, one that leads nowhere now among them, or of a struct and everything it holds without paths.

    Call it before removing a struct Blender addresses by name, as a modifier, a constraint or a compositor effect. Blender keeps the F-curves of a removed one for the next of that name.
    `shared` is whether F-curves go that another data-block runs as well.

    Returns:
        How many it removed.
    """

    def named(path: str) -> tuple[RnaOwner, tuple[str, int | None]]:
        for holder, member in member_at(owner, path).to_list():
            block, base = anchor(holder)
            return block, (joined(base, member.identifier), member.array_index.to_optional())
        block, base = anchor(owner)
        return block, (joined(base, path), None)

    def curves(block: bpy.types.ID) -> Iterable[bpy.types.ActionChannelbagFCurves | bpy.types.AnimDataDrivers]:
        used = data.action_slot if slot is None and (data := held_data(block)) is not None else slot
        alone = shared or used is None or all(user == block for user in used.users())
        found = (held_curves(block, slot) if alone else None, held_drivers(block) if drivers and slot is None else None)
        return (held for held in found if held is not None)

    def removed(at: tuple[bpy.types.ID, str]) -> int:
        def picked(curve: bpy.types.FCurve, rows: frozenset[tuple[str, int | None]] | None) -> bool:
            return beneath(curve.data_path, at[1]) if rows is None else not rows.isdisjoint(((curve.data_path, None), (curve.data_path, curve.array_index)))

        chosen: Mapping[RnaOwner, Iterable[tuple[str, int | None]] | None] = {at[0]: None} if paths is None else grouped(map(named, paths))
        wanted = ((block, None if rows is None else frozenset(rows)) for block, rows in chosen.items() if isinstance(block, bpy.types.ID))
        return sum(_removed(held, tuple(curve for curve in held if picked(curve, rows))) for block, rows in wanted for held in curves(block))

    return _anchor(owner).bind(lambda at: bpy_call(owner, removed, at))


def _removed(curves: bpy.types.ActionChannelbagFCurves | bpy.types.AnimDataDrivers, chosen: tuple[bpy.types.FCurve, ...], /) -> int:
    for block in dict.fromkeys(block for curve in chosen if (block := curve.id_data) is not None):
        editable(block)
    for curve in chosen:
        curves.remove(curve)
    return len(chosen)


def _anchor(struct: BpyStruct, /) -> Outcome[tuple[bpy.types.ID, str]]:
    """Returns the data-block that holds a struct's animation and the path its F-curves start with, empty for the data-block itself."""
    return bpy_call(struct, anchor, struct).bind(lambda at: typed(bpy.types.ID, struct, at[0]).map(lambda block: (block, at[1])))


def _beneath(curves: Iterable[bpy.types.FCurve] | None, prefix: str, /) -> tuple[tuple[bpy.types.FCurve, str], ...]:
    """Lists the F-curves on the struct at a path and on what it holds, each with the rest of its path."""
    return tuple((curve, rest.removeprefix(".")) for curve in (() if curves is None else curves) if beneath(curve.data_path, prefix) for rest in (curve.data_path.removeprefix(prefix),))


def _staged(path: str, /) -> str:
    return f'{path}["copy"]'


# --- [READING]


def animated_paths(owner: BpyStruct, /, *, muted: bool = True) -> Outcome[tuple[str, ...]]:
    """Returns the path of every member with an F-curve, in the action or in a strip, or with a driver, from a struct to it, on the struct and on what it holds.

    Without `muted`, what Blender passes over is left out, as a member it alone would move keeps the value it holds: a muted curve, group, strip or track, a curve without keys, the action and
    each track beside a solo one, and a driver that does not work.
    """

    def plays(curve: bpy.types.FCurve) -> bool:
        return muted or not (curve.mute or curve.is_empty or (curve.group is not None and curve.group.mute) or (curve.driver is not None and not curve.driver.is_valid))

    def played(strips: Iterable[bpy.types.NlaStrip]) -> Iterable[bpy.types.NlaStrip]:
        return (strip for strip in strips if muted or not strip.mute)

    def paths(place: tuple[bpy.types.ID, str]) -> tuple[str, ...]:
        block, prefix = place
        tracks = () if (data := held_data(block)) is None or not (muted or data.use_nla) else tuple(data.nla_tracks)
        solo = () if muted else tuple(track for track in tracks if track.is_solo)
        heard = solo or tuple(track for track in tracks if muted or not track.mute)
        strips = reachable(chain.from_iterable(played(track.strips) for track in heard), lambda strip: played(strip.strips))
        slots = (*(() if solo else (None,)), *(slot for strip in strips if (slot := strip.action_slot) is not None))
        return tuple(dict.fromkeys(rest for curves in (*(held_curves(block, slot) for slot in slots), held_drivers(block)) for curve, rest in _beneath(curves, prefix) if plays(curve)))

    return _anchor(owner).bind(lambda place: bpy_call(owner, paths, place))


def sample(owner: BpyStruct, path: str, frames: Iterable[float] | None = None, *, default: float | None = None, slot: bpy.types.ActionSlot | None = None) -> Outcome[NDArray[numpy.float64]]:
    """Reads a number, a flag or the number of an enum item as F-curves hold it at some frames, in the time of the action and without evaluating the scene.

    Returns:
        A value for each frame, or a row for each frame when the path names a whole array. A member with no F-curve holds `default`, or its present value.
        Without frames the one row is what the member holds now.
    """
    held = () if frames is None else tuple(frames)

    def sampled(member: _Numbers) -> NDArray[numpy.float64]:
        block, name = member.place or (None, "")
        curves = held_curves(block, slot) if block is not None else None

        def column(index: int, value: float) -> NDArray[numpy.float64]:
            if curves is None or (curve := curves.find(name, index=index)) is None:
                return numpy.full(len(held), value if default is None else default, dtype=numpy.float64)
            return member.stored(numpy.fromiter(map(curve.evaluate, held), dtype=numpy.float32, count=len(held)))

        now = member.values.astype(numpy.float64)[None]
        table = now if frames is None else numpy.stack(tuple(starmap(column, zip(member.channels, now[0].tolist(), strict=True))), axis=-1)
        return table if member.whole else table[:, 0]

    return _Numbers.of(owner, path).bind(lambda member: bpy_call(owner, sampled, member))


# --- [STRIPS]


def place_nla_strips(bindings: Mapping[bpy.types.ID, bpy.types.ActionSlot], /, *, frame: float, action_range: tuple[float, float] | None = None) -> Outcome[tuple[bpy.types.NlaStrip, ...]]:
    """Places a strip for each data-block on a track of its own, all from one frame and over one range of their actions.

    A slot serves one type of data-block from its first use on. One that has served none yet plays from a copy of its action for each type here.

    Returns:
        The strips in the order of the data-blocks, over the whole of the actions when no range is given.
    """

    def placed() -> Outcome[tuple[bpy.types.NlaStrip, ...]]:
        sources = tuple((owner, slot, slot_action(owner, slot)) for owner, slot in bindings.items())
        extents = tuple(action.frame_range[:] for action in dict.fromkeys(action for _, _, action in sources)) if action_range is None else (sorted(action_range),)
        starts, ends = zip(*extents, strict=True)
        start, end = min(starts), max(ends)

        with ExitStack() as rollback:

            @cache
            def copied(action: bpy.types.Action, _kind: "rna_enums.IdTypeItems") -> bpy.types.Action:
                return copied_action(rollback, action)

            def played(owner: bpy.types.ID, slot: bpy.types.ActionSlot, action: bpy.types.Action, /) -> tuple[bpy.types.ActionSlot, bpy.types.Action]:
                if slot.target_id_type != "UNSPECIFIED" or not action.is_editable or action.override_library is not None:
                    return slot, action
                owned = copied(action, owner.id_type)
                chosen = next(candidate for candidate in owned.slots if candidate.handle == slot.handle)
                if chosen.target_id_type == "UNSPECIFIED":
                    chosen.target_id_type = owner.id_type
                return chosen, owned

            targets = tuple((owner, action.name, *played(owner, slot, action)) for owner, slot, action in sources)
            strips = tuple(_placed_strip(rollback, *target, frame, start, start + 1 if start == end else end) for target in targets)
            return commit(Ok(strips), rollback)

    return bpy_call(tuple(bindings), placed).bind(identity) if bindings else Ok(())


def _placed_strip(rollback: ExitStack, owner: bpy.types.ID, name: str, slot: bpy.types.ActionSlot, action: bpy.types.Action, frame: float, start: float, end: float, /) -> bpy.types.NlaStrip:
    tracks = animation_data(owner, rollback).nla_tracks
    rollback.callback(setattr, tracks, "active", tracks.active)
    track = tracks.new()
    rollback.callback(tracks.remove, track)
    track.name = name
    strip = track.strips.new(name, math.floor(frame), action)
    strip.action_slot = slot
    strip.use_sync_length = False
    strip.extrapolation = "NOTHING"
    strip.action_frame_end = max(end, strip.action_frame_start)
    strip.action_frame_start = start
    strip.action_frame_end = end
    strip.frame_start_ui = frame
    return strip


# --- [SLOTS]


def held_data(owner: bpy.types.ID, /) -> bpy.types.AnimData | None:
    """Returns the animation data of a data-block, without making it."""
    return try_downcast(bpy.types.AnimData, getattr(owner, "animation_data", None))


def held_curves(owner: bpy.types.ID, slot: bpy.types.ActionSlot | None = None, /) -> bpy.types.ActionChannelbagFCurves | None:
    """Returns the F-curves of a slot, or of the one the data-block uses, without making either."""
    if slot is not None:
        bag = anim_utils.action_get_channelbag_for_slot(slot_action(owner, slot), slot)
    else:
        bag = None if (data := held_data(owner)) is None else anim_utils.animdata_get_channelbag_for_assigned_slot(data)
    return None if bag is None else bag.fcurves


def held_drivers(owner: bpy.types.ID, /) -> bpy.types.AnimDataDrivers | None:
    """Returns the drivers of a data-block that has animation data."""
    return None if (data := held_data(owner)) is None else data.drivers


def editable[T: bpy.types.ID](block: T, /) -> T:
    """Returns a data-block this file owns, raising for a linked one, as Blender keeps an edit of linked animation until its library loads again and drops it then."""
    if block.is_editable:
        return block
    raise RuntimeError(f"{block.name_full} is linked from a library")


def animation_data(owner: bpy.types.ID, rollback: ExitStack, /) -> bpy.types.AnimData:
    """Get or create animation data and arrange to remove new data on rollback."""
    editable(owner)
    if (held := held_data(owner)) is not None:
        return held
    if (data := owner.animation_data_create()) is None:
        raise TypeError(owner)
    rollback.callback(owner.animation_data_clear)
    return data


def slot_action(owner: bpy.types.ID, slot: bpy.types.ActionSlot, /) -> bpy.types.Action:
    """Resolve the action only when the slot can animate this data-block."""
    if isinstance(action := slot.id_data, bpy.types.Action) and slot.target_id_type in {owner.id_type, "UNSPECIFIED"}:
        return action
    raise TypeError(slot, owner)


def copied_action(rollback: ExitStack, action: bpy.types.Action, /) -> bpy.types.Action:
    """Copies an action into this file, removed again on rollback."""
    owned = unwrap(copy_id(action))
    rollback.callback(bpy.data.actions.remove, owned)
    owned.use_fake_user = False
    return owned


def _key_curves(rollback: ExitStack, owner: bpy.types.ID, slot: bpy.types.ActionSlot | None, /) -> tuple[bpy.types.ActionChannelbagFCurves, bool]:
    """Returns the F-curves of a slot or of the one the data-block uses, and whether it had none and was given one."""
    created = False
    if slot is None:
        data = animation_data(owner, rollback)
        created = data.action_slot is None
        slot = data.action_slot or _assigned_slot(rollback, owner, data)
    return anim_utils.action_ensure_channelbag_for_slot(editable(slot_action(owner, slot)), slot).fcurves, created


def _assigned_slot(rollback: ExitStack, owner: bpy.types.ID, data: bpy.types.AnimData, /) -> bpy.types.ActionSlot:
    """Gives a data-block the slot Blender would key it in, with an action where it has none."""
    identifier = data.last_slot_identifier
    if (action := data.action) is None:
        action = data.action = bpy.data.actions.new(f"{owner.name}Action")
        rollback.callback(bpy.data.actions.remove, action)
    handles = frozenset(slot.handle for slot in editable(action).slots)

    def release() -> None:
        assigned, data.action_slot = data.action_slot, None
        data.last_slot_identifier = identifier
        if assigned is not None and assigned.handle not in handles:
            action.slots.remove(assigned)

    rollback.callback(release)
    probe = action.fcurve_ensure_for_datablock(owner, _staged(""))
    bag = anim_utils.animdata_get_channelbag_for_assigned_slot(data)
    if bag is None or data.action_slot is None:
        raise TypeError(data)
    bag.fcurves.remove(probe)
    return data.action_slot


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Animation", "Driver", "Keyframes", "animate", "animated_paths", "clear_animation", "copy_animation", "place_nla_strips", "sample"]
