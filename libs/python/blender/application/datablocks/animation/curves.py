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
from expression import Error, Ok, option, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.rna.paths import beneath, joined
from rasm.datablocks.rna.structs import BpyStruct, path_from_id, property_at, rna_definition
from rasm.datablocks.rna.values import float_bounds, Value
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.iterables import grouped
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [VALUES] ---------------------------------------------------------------------------

ELEMENT: Final = re.compile(r"(?P<array>.+?)(?P<indices>(?:\[\d+\])+)", re.DOTALL)
CUSTOM: Final = re.compile(r'\["(?P<key>(?:\\.|[^"\\])*+)"\]\Z')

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

        def reached(at: str, /, *, coerce: bool) -> object:
            try:
                return property_at(root, at, coerce=coerce)
            except (IndexError, ReferenceError, ValueError):
                return None

        element = ELEMENT.fullmatch(path)
        found = reached(path, coerce=False)
        array = element["array"] if element is not None and isinstance(found, bool | int | float) else path
        held = reached(array, coerce=False) if array != path else found
        if not isinstance(held, bpy.types.bpy_prop) or isinstance(held, bpy.types.bpy_prop_collection):
            return Error(Fault.of(Reason.ABSENT, root, member=path))

        custom = CUSTOM.search(array)
        definition = None if custom is not None else try_downcast(bpy.types.Property, rna_definition(held.data).properties.get(array.rpartition(".")[2]))
        numbers = _numbers(held if isinstance(held, bpy.types.bpy_prop_array) else reached(array, coerce=True), definition)
        if numbers is None:
            return Error(Fault.of(Reason.ABSENT, root, member=path))
        owner, struct = held.id_data, held.data
        name = catch(held.path_from_id, exception=ValueError)().to_option().to_optional() if definition is None or definition.is_animatable else None
        indices = tuple(map(int, re.findall(r"\d+", element["indices"]))) if element is not None and array != path else ()
        channels = (int(numpy.ravel_multi_index(indices, numbers.shape)),) if indices else tuple(range(numbers.size))
        return Ok(
            cls(
                place=(owner, name) if owner is not None and name is not None else None,
                channels=channels,
                values=numbers.reshape(-1)[list(channels)],
                limits=_limits(struct, definition, custom),
                whole=numbers.ndim > 0 and not indices,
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


def _numbers(value: object, definition: bpy.types.Property | None, /) -> NDArray[numpy.bool_ | numpy.int64 | numpy.float64] | None:
    match value, definition:
        case str(), bpy.types.EnumProperty(enum_items=items):
            return numpy.asarray(items[value].value, dtype=numpy.int64) if value in items else None
        case bool() | int() | float() | bpy.types.bpy_prop_array(), _:
            held = numpy.array(value)
            return held if held.dtype.kind in "bif" else None
        case _:
            return None


def _limits(struct: BpyStruct | None, definition: bpy.types.Property | None, custom: re.Match[str] | None, /) -> tuple[float, float]:
    match definition:
        case bpy.types.IntProperty() as integer:
            return integer.hard_min, integer.hard_max
        case bpy.types.FloatProperty() as real if struct is not None:
            return float_bounds(struct, real)
        case None if custom is not None and struct is not None:
            try:
                manager = struct.id_properties_ui(bpy.utils.unescape_identifier(custom["key"]))
            except (KeyError, TypeError):
                return -math.inf, math.inf
            interface: Mapping[str, float] = manager.as_dict() if manager is not None else {}
            return interface.get("min", -math.inf), interface.get("max", math.inf)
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

    def edited(rows: tuple[tuple[tuple[bpy.types.ID, str], tuple[int, ...], Animation], ...]) -> Outcome[bool]:
        owners = grouped(((owner, isinstance(edit.source, Driver)), (path, channels, edit)) for (owner, path), channels, edit in rows)
        with ExitStack() as rollback:
            return commit(accumulated(_edited(rollback, owner, slot, held, driven=driven) for (owner, driven), held in owners.items()).map(any), rollback)

    def placed(owner: BpyStruct, edit: Animation) -> Outcome[tuple[tuple[bpy.types.ID, str], tuple[int, ...], Animation]]:
        return _Member.of(owner, edit.path).bind(
            lambda member: Ok((member.place, member.channels, edit)) if member.place is not None else Error(Fault.of(Reason.ABSENT, owner, member=f"animatable {edit.path}"))
        )

    return accumulated(starmap(placed, channels)).bind(edited)


def _edited(rollback: ExitStack, owner: bpy.types.ID, slot: bpy.types.ActionSlot | None, rows: tuple[tuple[str, tuple[int, ...], Animation], ...], /, *, driven: bool) -> Outcome[bool]:
    first, channels, _ = rows[0]
    if driven and slot is not None:
        return Error(Fault.of(BlenderReason.REFUSED, owner, TypeError(slot, Driver), member=first))
    try:
        curves, created = (animation_data(owner, rollback).drivers, False) if driven else key_curves(rollback, owner, first, channels[0], slot)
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
    except (AttributeError, ReferenceError, RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, owner, error, member=first))


def _written(owner: bpy.types.ID, edit: Animation, column: int, width: int, curve: bpy.types.FCurve, /) -> Outcome[bool]:
    source, modifiers = edit.source, edit.modifiers
    steps: tuple[Callable[[], Outcome[bool]], ...] = (
        lambda: _keyed(owner, source, column, width, curve) if isinstance(source, Keyframes) else _driven(source, curve),
        lambda: Ok(False) if modifiers is None else _modified(curve, modifiers),
        lambda: write(curve, edit.values).map(bool),
    )
    return completed(step() for step in steps).map(any)


def _keyed(owner: bpy.types.ID, source: Keyframes, column: int, width: int, curve: bpy.types.FCurve, /) -> Outcome[bool]:
    """Moves keys at the wanted frames with their handles, removes and adds the others in bulk, at the precision Blender stores."""
    if curve.sampled_points:
        return Error(Fault.of(Reason.UNMET, curve, member=curve.convert_to_keyframes.__name__))
    with numpy.errstate(over="ignore"):
        times = numpy.asarray(source.frames, dtype=numpy.float32)
        table = numpy.asarray(source.values, dtype=numpy.float32).reshape(len(times), width)
    if not (numpy.isfinite(times).all() and numpy.isfinite(table).all()):
        return Error(Fault.of(Reason.OUTSIDE, curve, member="finite frames and values"))

    points = curve.keyframe_points
    wanted, last = numpy.unique(times[::-1], return_index=True)
    heights = table[::-1, column][last]
    held = _keys(points, "co")
    place = numpy.searchsorted(wanted, held[:, 0])
    matched = numpy.append(wanted, numpy.float32(numpy.nan))[place] == held[:, 0]
    latest = numpy.append(held[1:, 0] != held[:-1, 0], True)[: len(held)]
    kept = numpy.where(matched, latest, not source.replace)
    targets = numpy.where(matched, numpy.append(heights, numpy.float32(0))[place], held[:, 1])
    moved, added, removed = kept & (targets != held[:, 1]), numpy.isin(wanted, held[:, 0], invert=True), numpy.flatnonzero(~kept)
    changed = bool(moved.any() or added.any() or removed.size)

    if moved.any():
        handles = {name: _keys(points, name) for name in ("handle_left", "handle_right")}
        shift = numpy.where(moved, targets - held[:, 1], numpy.float32(0))
        for name, handle in handles.items():
            handle[:, 1] += shift
            points.foreach_set(name, handle.reshape(-1))
        points.foreach_set("co", numpy.column_stack((held[:, 0], numpy.where(moved, targets, held[:, 1]))).reshape(-1))
    if removed.size == len(held):
        points.clear()
    else:
        seq.iter(lambda index: points.remove(points[index], fast=True))(removed[::-1].tolist())
    if added.any():
        points.add(int(added.sum()))
        points.foreach_set("co", numpy.concatenate((numpy.column_stack((held[kept, 0], targets[kept])), numpy.column_stack((wanted[added], heights[added])))).reshape(-1))
    if changed:
        curve.update_autoflags(owner)
        curve.update()
    return Ok(_interpolated(curve, wanted, source.interpolation) or changed)


def _interpolated(curve: bpy.types.FCurve, frames: NDArray[numpy.float32], interpolation: "rna_enums.BeztripleInterpolationModeItems | None", /) -> bool:
    match bpy.types.Keyframe.bl_rna.properties["interpolation"]:
        case bpy.types.EnumProperty(enum_items=items) if interpolation is not None:
            points = curve.keyframe_points
            held = numpy.empty(len(points), dtype=numpy.int32)
            points.foreach_get("interpolation", held)
            wanted = numpy.where(numpy.isin(_keys(points, "co")[:, 0], frames), numpy.int32(items[interpolation].value), held)
            if changed := not numpy.array_equal(held, wanted):
                points.foreach_set("interpolation", wanted)
                curve.update()
            return changed
        case _:
            return False


def _keys(points: bpy.types.FCurveKeyframePoints, member: str, /) -> NDArray[numpy.float32]:
    pairs = numpy.empty((len(points), 2), dtype=numpy.float32)
    points.foreach_get(member, pairs.reshape(-1))
    return pairs


def _driven(source: Driver, curve: bpy.types.FCurve, /) -> Outcome[bool]:
    def reconciled(driver: bpy.types.Driver) -> Outcome[bool]:
        def variable(item: bpy.types.DriverVariable, row: Mapping[str, Value]) -> Outcome[bool]:
            leading = {name: value for name, value in row.items() if name == "type"}
            return completed(write(item, members).map(bool) for members in (leading, {name: value for name, value in row.items() if name not in leading})).map(any)

        variables = driver.variables
        return completed(
            step()
            for step in (
                lambda: write(driver, source.values).map(bool),
                lambda: _reconciled(variables, source.variables, lambda live, row: row.get("name", live.name) == live.name, lambda _: Ok(variables.new()), variable, variables.remove),
            )
        ).map(any)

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
    """Puts the F-curves and drivers of a struct and of everything it holds on another struct of its type, in this data-block or another, in place of the animation there.

    Returns:
        How many it copied. A copied driver still reads what the first one reads. A fault leaves the target's own animation as it was.
    """

    def copied(origin: tuple[bpy.types.ID, str], place: tuple[bpy.types.ID, str]) -> Outcome[int]:
        block, prefix = place
        keys, drivers = (tuple((curve, joined(prefix, rest)) for curve, rest in _beneath(curves, origin[1])) for curves in (held_curves(origin[0]), held_drivers(origin[0])))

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

            keyed = key_curves(rollback, block, keys[0][1], keys[0][0].array_index, None)[0] if keys else held_curves(block)
            driven = animation_data(block, rollback).drivers if drivers else held_drivers(block)
            replaced = tuple((curves, tuple(curve for curve, _ in _beneath(curves, prefix))) for curves in (keyed, driven) if curves is not None)
            made = (*(key(keyed, *row) for row in keys if keyed is not None), *(drive(driven, *row) for row in drivers if driven is not None))
            for curves, chosen in replaced:
                _removed(curves, chosen)
            seq.iter(lambda row: setattr(row[0], "data_path", row[1]))(made)
            return len(made)

        with ExitStack() as rollback:
            return commit(bpy_call(target, duplicated, rollback), rollback)

    return combined(_anchor(source), _anchor(target)).bind(copied)


# --- [REMOVAL]


def clear_animation(owner: BpyStruct, paths: Iterable[str] | None = None, /, *, slot: bpy.types.ActionSlot | None = None, drivers: bool = True) -> Outcome[int]:
    """Removes the F-curves and drivers of the named members, or of a struct and everything it holds without paths.

    Call it before removing a struct Blender addresses by name, as a modifier, a constraint or a compositor effect. Blender keeps the F-curves of a removed one for the next of that name.

    Returns:
        How many it removed.
    """

    def removed(block: bpy.types.ID, chosen: Callable[[bpy.types.ActionChannelbagFCurves | bpy.types.AnimDataDrivers], Iterable[bpy.types.FCurve | None]], /) -> int:
        kinds = (held_curves(block, slot), held_drivers(block) if drivers and slot is None else None)
        return sum(_removed(curves, tuple(curve for curve in chosen(curves) if curve is not None)) for curves in kinds if curves is not None)

    def named(members: tuple[_Member, ...]) -> Outcome[int]:
        owners = grouped((block, (path, index)) for member in members if member.place is not None for block, path in (member.place,) for index in member.channels)
        return bpy_call(owner, lambda: sum(removed(block, lambda curves, held=channels: (curves.find(path, index=index) for path, index in dict.fromkeys(held))) for block, channels in owners.items()))

    if paths is not None:
        return accumulated(_Member.of(owner, path) for path in paths).bind(named)
    return _anchor(owner).bind(lambda place: bpy_call(owner, removed, place[0], lambda curves: (curve for curve, _ in _beneath(curves, place[1]))))


def _removed(curves: bpy.types.ActionChannelbagFCurves | bpy.types.AnimDataDrivers, chosen: tuple[bpy.types.FCurve, ...], /) -> int:
    for block in dict.fromkeys(block for curve in chosen if (block := curve.id_data) is not None):
        editable(block)
    for curve in chosen:
        curves.remove(curve)
    return len(chosen)


def _anchor(struct: BpyStruct, /) -> Outcome[tuple[bpy.types.ID, str]]:
    """Returns the data-block that holds a struct's animation and the path its F-curves start with, empty for the data-block itself."""
    return (
        bpy_call(struct, lambda: struct.id_data)
        .bind(lambda owner: option.of_optional(owner).to_result_with(lambda: Fault.of(Reason.ABSENT, struct, member=bpy.types.ID)))
        .bind(lambda owner: path_from_id(struct).to_result_with(lambda: Fault.of(Reason.ABSENT, struct, member=struct.path_from_id.__name__)).map(lambda path: (owner, path)))
    )


def _beneath(curves: Iterable[bpy.types.FCurve] | None, prefix: str, /) -> tuple[tuple[bpy.types.FCurve, str], ...]:
    """Lists the F-curves on the struct at a path and on what it holds, each with the rest of its path."""
    return tuple((curve, rest.removeprefix(".")) for curve in (() if curves is None else curves) if beneath(curve.data_path, prefix) for rest in (curve.data_path.removeprefix(prefix),))


def _staged(path: str, /) -> str:
    return f'{path}["copy"]'


# --- [SAMPLING]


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


def key_curves(rollback: ExitStack, owner: bpy.types.ID, path: str, index: int, slot: bpy.types.ActionSlot | None, /) -> tuple[bpy.types.ActionChannelbagFCurves, bool]:
    """Return the slot's curves and whether assigning the slot created the requested curve."""
    if slot is not None:
        return _slot_curves(rollback, owner, slot), False
    data = animation_data(owner, rollback)
    initialized = data.action_slot is None and _assigned_curve(rollback, owner, data, path, index)
    if (slot := data.action_slot) is None:
        raise TypeError(data)
    return _slot_curves(rollback, owner, slot), initialized


def _slot_curves(rollback: ExitStack, owner: bpy.types.ID, slot: bpy.types.ActionSlot, /) -> bpy.types.ActionChannelbagFCurves:
    action = editable(slot_action(owner, slot))
    if (bag := anim_utils.action_get_channelbag_for_slot(action, slot)) is not None:
        return bag.fcurves
    layer, strip = _first_strip(action)
    bag = anim_utils.action_ensure_channelbag_for_slot(action, slot)
    _remove_new_bag(rollback, action, layer, strip, bag)
    return bag.fcurves


def _first_strip(action: bpy.types.Action, /) -> tuple[bpy.types.ActionLayer | None, bpy.types.ActionStrip | None]:
    layer = next(iter(action.layers), None)
    return layer, None if layer is None else next(iter(layer.strips), None)


def _remove_new_bag(rollback: ExitStack, action: bpy.types.Action, layer: bpy.types.ActionLayer | None, strip: bpy.types.ActionStrip | None, bag: bpy.types.ActionChannelbag, /) -> None:
    match layer, strip:
        case None, _:
            rollback.callback(action.layers.remove, action.layers[0])
        case _, bpy.types.ActionKeyframeStrip():
            rollback.callback(strip.channelbags.remove, bag)
        case bpy.types.ActionLayer(), _:
            rollback.callback(layer.strips.remove, layer.strips[0])


def _assigned_curve(rollback: ExitStack, owner: bpy.types.ID, data: bpy.types.AnimData, path: str, index: int, /) -> bool:
    action = editable(_assigned_action(owner, data, rollback))
    layer, strip = _first_strip(action)
    existing = {bag.slot_handle: bag.fcurves.find(path, index=index) for bag in strip.channelbags} if isinstance(strip, bpy.types.ActionKeyframeStrip) else {}
    curve = action.fcurve_ensure_for_datablock(owner, path, index=index)
    match anim_utils.animdata_get_channelbag_for_assigned_slot(data):
        case bpy.types.ActionChannelbag() as bag if bag.slot_handle not in existing:
            _remove_new_bag(rollback, action, layer, strip, bag)
        case bpy.types.ActionChannelbag() as bag if existing[bag.slot_handle] is None:
            rollback.callback(bag.fcurves.remove, curve)
        case _:
            pass
    return existing.get(data.action_slot_handle) is None


def _assigned_action(owner: bpy.types.ID, data: bpy.types.AnimData, rollback: ExitStack, /) -> bpy.types.Action:
    match data.action:
        case bpy.types.Action() as action:
            previous_identifier = data.last_slot_identifier
            prior_slots = frozenset(slot.handle for slot in action.slots)

            def restore_slot() -> None:
                data.action_slot = None
                data.last_slot_identifier = previous_identifier
                for slot in tuple(slot for slot in action.slots if slot.handle not in prior_slots):
                    action.slots.remove(slot)

            rollback.callback(restore_slot)
            return action
        case _:
            action = bpy.data.actions.new(f"{owner.name}Action")
            rollback.callback(setattr, data, "last_slot_identifier", data.last_slot_identifier)
            rollback.callback(bpy.data.actions.remove, action)
            data.action = action
            return action


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Animation", "Driver", "FModifier", "Keyframes", "animate", "clear_animation", "copy_animation", "numeric_value", "sample"]
