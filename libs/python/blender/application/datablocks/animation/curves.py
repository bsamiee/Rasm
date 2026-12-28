"""Keyframes, drivers and F-curve modifiers on any member a data path names."""

from collections.abc import Callable, Iterable, Mapping, Sequence
from contextlib import ExitStack
from itertools import starmap, takewhile
import math
import re
from types import MappingProxyType
from typing import Final, Self, TYPE_CHECKING

import bpy
from bpy_extras import anim_utils
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.evaluation.geometry import member_values
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import beneath, joined
from rasm.datablocks.rna.structs import BpyStruct, RnaOwner
from rasm.datablocks.rna.values import DTYPES, float_bounds, Value
from rasm.datablocks.rna.writes import anchor, CustomProperty, member_at, write
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason, typed
from rasm.records.iterables import grouped
from rasm.records.transactions import commit, unwrap

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [VALUES] ---------------------------------------------------------------------------

ELEMENT: Final = re.compile(r'(?P<array>.+"\])\[(?P<index>\d+)\]', re.DOTALL)
"""Path of one element of a custom property, which has no definition to say how long it is."""

KEYFRAME: Final = tuple(prop.identifier for prop in bpy.types.Keyframe.bl_rna.properties if type(prop) in DTYPES and prop.identifier != "co_ui")
"""Members Blender stores for a key, the frame and value among them."""

# --- [TYPES] ----------------------------------------------------------------------------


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


class FModifier(msgspec.Struct, frozen=True, kw_only=True):
    """F-curve modifier type and desired members."""

    kind: "rna_enums.FmodifierTypeItems"
    values: Mapping[str, Value] = MappingProxyType({})


class Animation(msgspec.Struct, frozen=True, kw_only=True):
    """Keys or a driver for the member a data path names, the text of "Copy Data Path".

    The path starts at the struct it is given with. It can name a custom property (`["phase"]`), one element of an array (`location[2]`) or a member of an embedded node tree.
    `values` sets members of the F-curve itself, as `{"extrapolation": "LINEAR"}`. `modifiers` replaces its modifiers, and `None` leaves them.
    """

    path: str
    source: Keyframes | Driver
    values: Mapping[str, Value] = MappingProxyType({})
    modifiers: tuple[FModifier, ...] | None = None


class _Member(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Numeric member a data path reached, with one channel for each element it stands for.

    `place` is the data-block and the path its F-curves name, `None` where Blender animates nothing.
    """

    place: tuple[bpy.types.ID, str] | None
    channels: tuple[int, ...]
    values: NDArray[numpy.bool_ | numpy.int64 | numpy.float64]
    limits: tuple[float, float]
    whole: bool

    @classmethod
    def of(cls, root: BpyStruct, path: str, /) -> Outcome[Self]:
        """Resolves a data path from a struct, through a pointer into another data-block when the path leads there."""
        element = ELEMENT.fullmatch(path)
        found = member_at(root, path if element is None else element["array"])
        return found.bind(lambda at: cls._read(*at, None if element is None else int(element["index"]))).to_result_with(lambda: Fault.of(Reason.ABSENT, root, member=path))

    @classmethod
    def _read(cls, holder: RnaOwner, member: Descriptor | CustomProperty, element: int | None, /) -> Option[Self]:
        if isinstance(member, Descriptor) and type(member.prop) not in DTYPES:
            return NOTHING
        match member, member.live(holder):
            case Descriptor(prop=bpy.types.EnumProperty(enum_items=items)), str(identifier) if identifier in items:
                held = numpy.asarray(items[identifier].value)
            case _, value:
                held = numpy.asarray(value)
        if held.dtype.kind not in "bif" or (element is not None and (held.ndim == 0 or element >= held.size)):
            return NOTHING
        values = held.reshape(-1) if element is None else held[element : element + 1]
        channel = member.array_index.to_optional() if isinstance(member, Descriptor) else element
        block, base = anchor(holder)
        match member:
            case Descriptor(prop=prop):
                name, animates = prop.identifier, prop.is_animatable
            case CustomProperty(name=name):
                animates = True
        return Some(
            cls(
                place=(block, joined(base, name)) if animates and isinstance(block, bpy.types.ID) else None,
                channels=tuple(range(values.size)) if channel is None else (channel,),
                values=values,
                limits=_limits(holder, member),
                whole=held.ndim > 0 and element is None,
            )
        )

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

# --- [MEMBERS]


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


def numeric_value(owner: BpyStruct, path: str, /) -> Outcome[float]:
    """Reads a number, a flag, an array element or the number of an enum item, as an F-curve would hold it."""
    return _Member.of(owner, path).filter_with(lambda member: not member.whole, lambda _: Fault.of(Reason.ABSENT, owner, member=path)).map(lambda member: float(member.values[0]))


# --- [EDITING]


def animate(channels: Iterable[tuple[BpyStruct, Animation]], /, *, slot: bpy.types.ActionSlot | None = None) -> Outcome[bool]:
    """Keys and drives members together, in the slot given or the one each data-block uses, made when it has none.

    Returns:
        Whether anything changed. Paths that name nothing are faults before the first edit, and a fault removes the F-curves this call made.
    """

    def placed(owner: BpyStruct, edit: Animation) -> Outcome[tuple[tuple[bpy.types.ID, bool], tuple[str, tuple[int, ...], Animation]]]:
        def addressed(member: _Member) -> Outcome[tuple[tuple[bpy.types.ID, bool], tuple[str, tuple[int, ...], Animation]]]:
            if member.place is None:
                return Error(Fault.of(Reason.ABSENT, owner, member=f"animatable {edit.path}"))
            block, path = member.place
            return Ok(((block, isinstance(edit.source, Driver)), (path, member.channels, edit)))

        return _Member.of(owner, edit.path).bind(addressed)

    def edited(rows: tuple[tuple[tuple[bpy.types.ID, bool], tuple[str, tuple[int, ...], Animation]], ...]) -> Outcome[bool]:
        with ExitStack() as rollback:
            changes = (bpy_call(block, _edited, rollback, block, slot, held, driven=driven).bind(lambda answer: answer) for (block, driven), held in grouped(rows).items())
            return commit(accumulated(changes).map(any), rollback)

    return accumulated(starmap(placed, channels)).bind(edited)


def _edited(rollback: ExitStack, owner: bpy.types.ID, slot: bpy.types.ActionSlot | None, rows: tuple[tuple[str, tuple[int, ...], Animation], ...], /, *, driven: bool) -> Outcome[bool]:
    first, channels, _ = rows[0]
    if driven and slot is not None:
        return Error(Fault.of(BlenderReason.REFUSED, owner, TypeError(slot, Driver), member=first))
    curves, created = (animation_data(owner, rollback).drivers, False) if driven else _key_curves(rollback, owner, slot)
    held = curves if len(rows) > 1 or len(channels) > 1 else (curves.find(first, index=channels[0]),)
    live = {(curve.data_path, curve.array_index): curve for curve in held if curve is not None}

    def written(path: str, channels: tuple[int, ...], edit: Animation, column: int) -> Outcome[bool]:
        address = path, channels[column]
        if (present := live.get(address)) is not None:
            return _written(owner, edit, column, len(channels), present)
        curve = live[address] = curves.new(path, index=channels[column])
        rollback.callback(lambda: curves.remove(curve))
        return _written(owner, edit, column, len(channels), curve).map(lambda _: True)

    return accumulated(written(*row, column) for row in rows for column in range(len(row[1]))).map(lambda changes: created or any(changes))


def _written(owner: bpy.types.ID, edit: Animation, column: int, width: int, curve: bpy.types.FCurve, /) -> Outcome[bool]:
    source, modifiers = edit.source, edit.modifiers
    steps: tuple[Callable[[], Outcome[bool]], ...] = (
        lambda: _keyed(owner, source, column, width, curve) if isinstance(source, Keyframes) else _driven(source, curve),
        lambda: Ok(False) if modifiers is None else _modified(curve, modifiers),
        lambda: write(curve, edit.values).map(bool),
    )
    return completed(step() for step in steps).map(any)


def _keyed(owner: bpy.types.ID, source: Keyframes, column: int, width: int, curve: bpy.types.FCurve, /) -> Outcome[bool]:
    """Gives a curve its keys in one pass, at the precision Blender stores. A key that stays keeps all it holds, and its handles move with it."""
    if curve.sampled_points:
        return Error(Fault.of(Reason.UNMET, curve, member=curve.convert_to_keyframes.__name__))
    with numpy.errstate(over="ignore"):
        times = numpy.asarray(source.frames, dtype=numpy.float32)
        table = numpy.asarray(source.values, dtype=numpy.float32).reshape(len(times), width)
    if not (numpy.isfinite(times).all() and numpy.isfinite(table).all()):
        return Error(Fault.of(Reason.OUTSIDE, curve, member="finite frames and values"))

    wanted, last = numpy.unique(times[::-1], return_index=True)
    heights = table[::-1, column][last]
    held = {name: member_values(curve, "keyframe_points", name) for name in KEYFRAME}
    frames = held["co"][:, 0]
    place = numpy.searchsorted(wanted, frames)
    matched = numpy.append(wanted, numpy.float32(numpy.nan))[place] == frames
    latest = numpy.append(frames[1:] != frames[:-1], True)[: len(frames)]
    kept = numpy.flatnonzero(numpy.where(matched, latest, not source.replace))
    added = numpy.isin(wanted, frames, invert=True)

    keys = {name: values[kept] for name, values in held.items()}
    targets = numpy.where(matched[kept], numpy.append(heights, numpy.float32(0))[place[kept]], keys["co"][:, 1])
    for handle in ("handle_left", "handle_right"):
        keys[handle][:, 1] += targets - keys["co"][:, 1]
    keys["co"][:, 1] = targets
    fresh: dict[str, NDArray[numpy.float32 | numpy.int32]] = {"co": numpy.column_stack((wanted[added], heights[added]))}
    match bpy.types.Keyframe.bl_rna.properties["interpolation"]:
        case bpy.types.EnumProperty(enum_items=items) if source.interpolation is not None:
            fresh["interpolation"] = numpy.full(int(added.sum()), items[source.interpolation].value, dtype=numpy.int32)
            keys["interpolation"][matched[kept]] = items[source.interpolation].value
        case _:
            pass
    if len(kept) == len(frames) and not added.any() and all(numpy.array_equal(keys[name], held[name]) for name in KEYFRAME):
        return Ok(False)

    points = curve.keyframe_points
    points.clear()
    points.add(len(kept) + int(added.sum()))
    for name, values in keys.items():
        whole = member_values(curve, "keyframe_points", name)
        whole[: len(kept)] = values
        whole[len(kept) :] = fresh.get(name, whole[len(kept) :])
        points.foreach_set(name, whole.reshape(-1))
    curve.update_autoflags(owner)
    curve.update()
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

    return option.of_optional(curve.driver).to_result_with(lambda: Fault.of(Reason.ABSENT, curve, member="driver")).bind(reconciled)


def _modified(curve: bpy.types.FCurve, desired: tuple[FModifier, ...], /) -> Outcome[bool]:
    return _reconciled(
        curve.modifiers,
        desired,
        lambda modifier, row: modifier.type == row.kind,
        lambda row: option.of_optional(curve.modifiers.new(row.kind)).to_result_with(lambda: Fault.of(Reason.ABSENT, curve.modifiers, member=row.kind)),
        lambda modifier, row: write(modifier, row.values).map(bool),
        curve.modifiers.remove,
    )


def _reconciled[R, T](
    held: Iterable[T], desired: tuple[R, ...], matches: Callable[[T, R], bool], create: Callable[[R], Outcome[T]], update: Callable[[T, R], Outcome[bool]], remove: Callable[[T], None], /
) -> Outcome[bool]:
    live = tuple(held)
    keep = sum(1 for _ in takewhile(lambda pair: matches(*pair), zip(live, desired)))

    def added(row: R) -> Outcome[bool]:
        return create(row).bind(lambda item: update(item, row))

    seq.iter(remove)(live[keep:])
    return accumulated((*map(update, live[:keep], desired), *map(added, desired[keep:]))).map(lambda changes: keep != len(live) or keep != len(desired) or any(changes))


# --- [COPIES]


def copy_animation(source: BpyStruct, target: BpyStruct, /) -> Outcome[int]:
    """Puts the animation of a struct and of everything it holds on another struct of its type, in this data-block or another, in place of the animation there.

    A whole data-block also hands over its tracks. It shares an action linked from a library and the actions of its strips, and copies a local action of its own.

    Returns:
        How many F-curves, drivers and strips it copied. A copied driver still reads what the first one reads. A fault leaves the target's own animation as it was.
    """

    def copied(origin: tuple[bpy.types.ID, str], place: tuple[bpy.types.ID, str]) -> Outcome[int]:
        (holder, base), (block, prefix) = origin, place
        whole = getattr(holder, "animation_data", None) if not base and not prefix else None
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
            handed = _handed(rollback, whole, block) if isinstance(whole, bpy.types.AnimData) else 0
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
            unwrap(write(placed, {held.member: held.live(strip) for held in Descriptor.saved(strip) if held.valued()}))
    for track in tracks:
        if track.is_override_data:
            track.mute = True
        else:
            data.nla_tracks.remove(track)
    curves = held_curves(owner)
    return (0 if curves is None else len(curves)) + sum(len(track.strips) for track in source.nla_tracks)


# --- [REMOVAL]


def clear_animation(
    owner: BpyStruct, paths: Iterable[str] | Callable[[str], bool] | None = None, /, *, slot: bpy.types.ActionSlot | None = None, drivers: bool = True, shared: bool = True
) -> Outcome[int]:
    """Removes the F-curves and drivers of the named members, or of a struct and everything it holds without paths. A function picks them by the path from the struct, one that leads nowhere now among them.

    Call it before removing a struct Blender addresses by name, as a modifier, a constraint or a compositor effect. Blender keeps the F-curves of a removed one for the next of that name.
    `shared` is whether F-curves go that another data-block runs as well.

    Returns:
        How many it removed.
    """

    def removed(block: bpy.types.ID, chosen: Callable[[bpy.types.ActionChannelbagFCurves | bpy.types.AnimDataDrivers], Iterable[bpy.types.FCurve | None]], /) -> int:
        data = getattr(block, "animation_data", None)
        used = data.action_slot if slot is None and isinstance(data, bpy.types.AnimData) else slot
        alone = shared or used is None or all(user == block for user in used.users())
        kinds = (held_curves(block, slot) if alone else None, held_drivers(block) if drivers and slot is None else None)
        return sum(_removed(curves, tuple(curve for curve in chosen(curves) if curve is not None)) for curves in kinds if curves is not None)

    def named(members: tuple[_Member, ...]) -> Outcome[int]:
        owners = grouped((block, (path, index)) for member in members if member.place is not None for block, path in (member.place,) for index in member.channels)
        return bpy_call(owner, lambda: sum(removed(block, lambda curves, held=channels: (curves.find(path, index=index) for path, index in dict.fromkeys(held))) for block, channels in owners.items()))

    if paths is not None and not callable(paths):
        return accumulated(_Member.of(owner, path) for path in paths).bind(named)
    return _anchor(owner).bind(lambda place: bpy_call(owner, removed, place[0], lambda curves: (curve for curve, rest in _beneath(curves, place[1]) if paths is None or paths(rest))))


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


def animated_paths(owner: BpyStruct, /) -> Outcome[tuple[str, ...]]:
    """Returns the path of every member with an F-curve or a driver, from a struct to it, on the struct and on what it holds."""
    return _anchor(owner).map(lambda place: tuple(dict.fromkeys(rest for curves in (held_curves(place[0]), held_drivers(place[0])) for _, rest in _beneath(curves, place[1]))))


def sample(owner: BpyStruct, path: str, frames: Iterable[float], *, default: float | None = None, slot: bpy.types.ActionSlot | None = None) -> Outcome[NDArray[numpy.float64]]:
    """Reads what a member holds at frames of its F-curves without evaluating the scene, the frames in the time of the action.

    Returns:
        A value for each frame, or a row for each frame when the path names a whole array. A member with no F-curve holds `default`, or its present value.
    """
    held = tuple(frames)

    def sampled(member: _Member) -> NDArray[numpy.float64]:
        owner, path = member.place or (None, "")
        curves = held_curves(owner, slot) if owner is not None else None

        def column(index: int, value: float) -> NDArray[numpy.float64]:
            curve = curves.find(path, index=index) if curves is not None else None
            if curve is None:
                return numpy.full(len(held), value if default is None else default, dtype=numpy.float64)
            return member.stored(numpy.fromiter(map(curve.evaluate, held), dtype=numpy.float32, count=len(held)))

        table = numpy.stack(tuple(starmap(column, zip(member.channels, map(float, member.values), strict=True))), axis=-1)
        return table if member.whole else table[:, 0]

    return _Member.of(owner, path).bind(lambda member: bpy_call(owner, sampled, member))


# --- [SLOTS]


def held_curves(owner: bpy.types.ID, slot: bpy.types.ActionSlot | None = None, /) -> bpy.types.ActionChannelbagFCurves | None:
    """Returns the F-curves of a slot, or of the one the data-block uses, without making either."""
    if slot is not None:
        bag = anim_utils.action_get_channelbag_for_slot(slot_action(owner, slot), slot)
    else:
        data = getattr(owner, "animation_data", None)
        bag = anim_utils.animdata_get_channelbag_for_assigned_slot(data) if isinstance(data, bpy.types.AnimData) else None
    return None if bag is None else bag.fcurves


def held_drivers(owner: bpy.types.ID, /) -> bpy.types.AnimDataDrivers | None:
    """Returns the drivers of a data-block that has animation data."""
    data = getattr(owner, "animation_data", None)
    return data.drivers if isinstance(data, bpy.types.AnimData) else None


def editable[T: bpy.types.ID](block: T, /) -> T:
    """Returns a data-block this file owns, raising for a linked one, as Blender keeps an edit of linked animation until its library loads again and drops it then."""
    if block.is_editable:
        return block
    raise RuntimeError(f"{block.name_full} is linked from a library")


def animation_data(owner: bpy.types.ID, rollback: ExitStack, /) -> bpy.types.AnimData:
    """Get or create animation data and arrange to remove new data on rollback."""
    editable(owner)
    if isinstance(data := getattr(owner, "animation_data", None), bpy.types.AnimData):
        return data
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
    if not isinstance(owned := action.copy(), bpy.types.Action):
        raise TypeError(action)
    rollback.callback(bpy.data.actions.remove, owned)
    owned.use_fake_user = False
    return owned


def _key_curves(rollback: ExitStack, owner: bpy.types.ID, slot: bpy.types.ActionSlot | None, /) -> tuple[bpy.types.ActionChannelbagFCurves, bool]:
    """Returns the F-curves of a slot or of the one the data-block uses, and whether it had none and was given one."""
    chosen = slot if slot is not None else animation_data(owner, rollback).action_slot
    held = chosen if chosen is not None else _assigned_slot(rollback, owner, animation_data(owner, rollback))
    return anim_utils.action_ensure_channelbag_for_slot(editable(slot_action(owner, held)), held).fcurves, chosen is None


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

__all__ = ["Animation", "Driver", "FModifier", "Keyframes", "animate", "animated_paths", "clear_animation", "copy_animation", "numeric_value", "sample"]
