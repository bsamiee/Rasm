"""RNA animation channel editing and sampling."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import starmap, takewhile
from types import MappingProxyType
from typing import TYPE_CHECKING

import bpy
from bpy_extras import anim_utils
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.animation.actions import animation_data, editable, held_curves, held_drivers, key_curves, slot_action
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.limits import float_bounds
from rasm.datablocks.rna.paths import rna, RnaPath
from rasm.datablocks.rna.structs import BpyStruct, path_from_id, RnaOwner, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned, differing, written
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.structs import Case
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Keyframes(Case, frozen=True, kw_only=True):
    """Desired frame and value pairs. A merge keeps frames outside the supplied points."""

    points: tuple[tuple[float, float], ...]
    replace: bool = True


class Driver(Case, frozen=True, kw_only=True):
    """Driver members and one member mapping per variable in native order."""

    values: Mapping[RnaPath, Value] = MappingProxyType({})
    variables: tuple[Mapping[RnaPath, Value], ...] = ()


class FModifier(msgspec.Struct, frozen=True, kw_only=True):
    """F-curve modifier type and desired members."""

    kind: "rna_enums.FmodifierTypeItems"
    values: Mapping[RnaPath, Value] = MappingProxyType({})


class Animation[S: Keyframes | Driver = Keyframes | Driver](msgspec.Struct, frozen=True, kw_only=True):
    """Desired animation for one scalar member or array element."""

    path: RnaPath
    source: S
    modifiers: tuple[FModifier, ...] | None = None
    mute: bool | None = None

    def apply(self, block: BpyStruct, *, slot: bpy.types.ActionSlot | None = None) -> Outcome[bool]:
        """Reconciles keys in the explicit or assigned slot, or drivers on the owning ID."""
        return _animated(((block, self),), slot)

    def clear(self, block: BpyStruct, *, slot: bpy.types.ActionSlot | None = None) -> Outcome[None]:
        """Removes a curve from the explicit or assigned slot, or the ID's drivers."""
        return _channel(block, self.path).bind(lambda found: _cleared(found, slot, driven=isinstance(self.source, Driver)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _channel(owner: RnaOwner, path: RnaPath, /) -> Outcome[tuple[bpy.types.ID, str, int]]:
    return Descriptor.located(owner, path).bind(lambda found: _addressed(*found).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member=rna(path))))


def _addressed(owner: RnaOwner, descriptor: Descriptor, /) -> Option[tuple[bpy.types.ID, str, int]]:
    """Returns an animatable member's native ID, property path and flat channel index."""
    match owner:
        case bpy.types.bpy_struct(id_data=bpy.types.ID() as block) if descriptor.prop.is_animatable and bool(descriptor.coordinates) == bool(Descriptor.dimensions(descriptor.prop)):
            return path_from_id(owner).map(lambda path: (block, rna((*path, descriptor.prop.identifier)), descriptor.array_index.default_value(0)))
        case _:
            return NOTHING


def _curves(owner: bpy.types.ID, slot: bpy.types.ActionSlot | None, /, *, driven: bool = False) -> bpy.types.ActionChannelbagFCurves | bpy.types.AnimDataDrivers | None:
    match driven, slot:
        case True, bpy.types.ActionSlot():
            raise TypeError(slot, Driver)
        case _, bpy.types.ActionSlot():
            bag = anim_utils.action_get_channelbag_for_slot(slot_action(owner, slot), slot)
        case _:
            data = struct_at(owner, ("animation_data",), bpy.types.AnimData).to_optional()
            if driven:
                return None if data is None else data.drivers
            bag = anim_utils.animdata_get_channelbag_for_assigned_slot(data)
    return None if bag is None else bag.fcurves


# --- [EDITING]


def animate(channels: Iterable[tuple[BpyStruct, Animation[Keyframes]]], /, *, slot: bpy.types.ActionSlot | None = None) -> Outcome[bool]:
    """Edits keyed channels together, binding and indexing each Action channelbag once."""
    return _animated(channels, slot)


def _animated[S: Keyframes | Driver](channels: Iterable[tuple[BpyStruct, Animation[S]]], slot: bpy.types.ActionSlot | None, /) -> Outcome[bool]:
    def written_batch(edits: tuple[tuple[tuple[bpy.types.ID, str, int], Animation[S]], ...]) -> Outcome[bool]:
        grouped: defaultdict[tuple[bpy.types.ID, bool], list[tuple[str, int, Animation[S]]]] = defaultdict(list)
        for (owner, path, index), edit in edits:
            grouped[owner, isinstance(edit.source, Driver)].append((path, index, edit))

        with ExitStack() as rollback:

            def edit_owner(target: tuple[bpy.types.ID, bool], rows: list[tuple[str, int, Animation[S]]]) -> Outcome[bool]:
                owner, driven = target
                path, index, _ = rows[0]
                if driven and slot is not None:
                    return Error(Fault.of(BlenderReason.REFUSED, owner, TypeError(slot, Driver), member=path))
                try:
                    curves, created_first = (animation_data(owner, rollback).drivers, False) if driven else key_curves(rollback, owner, path, index, slot)
                    available = {(path, index): curves.find(path, index=index)} if len(rows) == 1 else {(curve.data_path, curve.array_index): curve for curve in curves}

                    def write(name: str, component: int, edit: Animation[S]) -> Outcome[bool]:
                        address = name, component
                        current = available.get(address)
                        if current is not None:
                            return _write(edit, owner, current)
                        curve = curves.new(name, index=component)
                        available[address] = curve
                        rollback.callback(lambda: curves.remove(curve))
                        return _write(edit, owner, curve).map(lambda _: True)

                    return accumulated(starmap(write, rows)).map(lambda changes: created_first or any(changes))
                except (AttributeError, ReferenceError, RuntimeError, TypeError, ValueError) as error:
                    return Error(Fault.of(BlenderReason.REFUSED, owner, error, member=path))

            return commit(accumulated(starmap(edit_owner, grouped.items())).map(any), rollback)

    return accumulated(_channel(owner, edit.path).map(lambda address: (address, edit)) for owner, edit in channels).bind(written_batch)


def _write[S: Keyframes | Driver](edit: Animation[S], owner: bpy.types.ID, curve: bpy.types.FCurve, /) -> Outcome[bool]:
    changed = _keyed(owner, edit.source, curve) if isinstance(edit.source, Keyframes) else _driven(edit.source, curve)
    return changed.bind(lambda content: _modified(curve, edit.modifiers).map(lambda modified: content | modified) if edit.modifiers is not None else Ok(content)).bind(
        lambda modified: written(curve, ("mute",), value=edit.mute).map(lambda prior: modified | prior.is_some()) if edit.mute is not None else Ok(modified)
    )


def _keyed(owner: bpy.types.ID, source: Keyframes, curve: bpy.types.FCurve, /) -> Outcome[bool]:
    """Reconciles exact float32 time and value while preserving metadata at retained times."""
    co = bpy.types.Keyframe.bl_rna.properties["co"]
    frames = curve.keyframe_points
    with numpy.errstate(over="ignore"):
        coordinates = numpy.asarray(source.points, dtype=numpy.float32)
    match bool(curve.sampled_points), bool(numpy.isfinite(coordinates).all()):
        case True, _:
            return Error(Fault.of(Reason.UNMET, curve, member=curve.convert_to_keyframes.__name__))
        case _, False:
            return Error(Fault.of(Reason.OUTSIDE, curve, member=co.identifier))
        case False, True:
            pass
    desired: dict[float, float] = dict(coordinates.tolist())
    buffer = numpy.empty((len(frames), 2), dtype=numpy.float32)
    frames.foreach_get(co.identifier, buffer.ravel())
    before: list[list[float]] = buffer.tolist()
    current = {frame: index for index, (frame, _) in enumerate(before)}
    retained_keys = {
        index: (frame, desired.get(frame, value)) for index, (frame, value) in enumerate(before) if (frame not in desired and not source.replace) or (frame in desired and current[frame] == index)
    }
    removed = tuple(index for index in reversed(range(len(frames))) if index not in retained_keys)
    added = tuple((frame, value) for frame, value in desired.items() if frame not in current)
    changed = tuple((index, pair) for index, pair in retained_keys.items() if pair[1] != before[index][1])

    if not (removed or added or changed):
        return Ok(False)
    seq.iter(lambda row: setattr(frames[row[0]], "co_ui", Vector(row[1])))(changed)
    if removed and len(removed) == len(frames):
        frames.clear()
    else:
        seq.iter(lambda index: frames.remove(frames[index], fast=True))(removed)
    if added:
        frames.add(len(added))
        positions = (*retained_keys.values(), *added)
        frames.foreach_set(co.identifier, numpy.asarray(positions, dtype=numpy.float32).ravel())
    curve.update_autoflags(owner)
    curve.update()
    return Ok(True)


def _driven(source: Driver, curve: bpy.types.FCurve, /) -> Outcome[bool]:
    def reconcile(driver: bpy.types.Driver) -> Outcome[bool]:
        def variable(item: bpy.types.DriverVariable, row: Mapping[RnaPath, Value]) -> Outcome[bool]:
            kind = ("type",)
            selection = _changed_members(item, {kind: row[kind]}) if kind in row else Ok(False)
            return selection.bind(lambda changed: _changed_members(item, {path: value for path, value in row.items() if path != kind}).map(lambda rest: changed | rest))

        return _changed_members(driver, source.values).bind(
            lambda changed: _reconciled(
                driver.variables, source.variables, lambda live, row: row.get(("name",), live.name) == live.name, lambda _: Ok(driver.variables.new()), variable, driver.variables.remove
            ).map(lambda variables: changed | variables)
        )

    return option.of_optional(curve.driver).to_result_with(lambda: Fault.of(Reason.ABSENT, curve, member="driver")).bind(reconcile)


def _modified(curve: bpy.types.FCurve, desired: tuple[FModifier, ...], /) -> Outcome[bool]:
    return _reconciled(
        curve.modifiers,
        desired,
        lambda modifier, row: modifier.type == row.kind,
        lambda row: option.of_optional(curve.modifiers.new(row.kind)).to_result_with(lambda: Fault.of(Reason.ABSENT, curve.modifiers, member=row.kind)),
        lambda modifier, row: _changed_members(modifier, row.values),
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


def _changed_members(owner: BpyStruct, values: Mapping[RnaPath, Value], /) -> Outcome[bool]:
    return assigned(owner, changes).map(lambda _: bool(changes)) if (changes := differing(owner, values)) else Ok(False)


# --- [COPIES]


def copy_animation(source: BpyStruct, target: BpyStruct, /) -> Outcome[int]:
    """Puts the F-curves and drivers of a struct and of everything it holds on another struct of its type, in this data-block or another, in place of the animation there.

    Returns:
        How many it copied. A copied driver still reads what the first one reads. A fault leaves the target's own animation as it was.
    """

    def copied(origin: tuple[bpy.types.ID, str], place: tuple[bpy.types.ID, str]) -> Outcome[int]:
        block, prefix = place
        keys, drivers = (tuple((curve, _joined(prefix, rest)) for curve, rest in _beneath(curves, origin[1])) for curves in (held_curves(origin[0]), held_drivers(origin[0])))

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


def clear_keyframes(owner: BpyStruct, paths: Iterable[RnaPath], /, *, slot: bpy.types.ActionSlot | None = None) -> Outcome[None]:
    """Removes selected keyed channels by their RNA paths."""
    return accumulated(_channel(owner, path).bind(lambda found: _cleared(found, slot)) for path in paths).map(lambda _: None)


def _cleared(channel: tuple[bpy.types.ID, str, int], slot: bpy.types.ActionSlot | None, /, *, driven: bool = False) -> Outcome[None]:
    owner, path, index = channel
    try:
        if (held := _curves(owner, slot, driven=driven)) is not None and (curve := held.find(path, index=index)) is not None:
            held.remove(curve)
    except (ReferenceError, RuntimeError, TypeError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, owner, error, member=path))
    return Ok(None)


def clear_animation(owner: BpyStruct, /, *, slot: bpy.types.ActionSlot | None = None, drivers: bool = True) -> Outcome[int]:
    """Removes the F-curves and drivers of a struct and of everything it holds.

    Call it before removing a struct Blender addresses by name, as a modifier, a constraint or a compositor effect. Blender keeps the F-curves of a removed one for the next of that name.

    Returns:
        How many it removed.
    """

    def removed(block: bpy.types.ID, prefix: str) -> int:
        kinds = (held_curves(block, slot), held_drivers(block) if drivers and slot is None else None)
        return sum(_removed(curves, tuple(curve for curve, _ in _beneath(curves, prefix))) for curves in kinds if curves is not None)

    return _anchor(owner).bind(lambda place: bpy_call(owner, removed, *place))


def _removed(curves: bpy.types.ActionChannelbagFCurves | bpy.types.AnimDataDrivers, chosen: tuple[bpy.types.FCurve, ...], /) -> int:
    for block in dict.fromkeys(block for curve in chosen if (block := curve.id_data) is not None):
        editable(block)
    for curve in chosen:
        curves.remove(curve)
    return len(chosen)


def _anchor(struct: BpyStruct, /) -> Outcome[tuple[bpy.types.ID, str]]:
    """Returns the data-block that holds a struct's animation and the path its F-curves start with, empty for the data-block itself."""
    if isinstance(struct, bpy.types.ID):
        return Ok((struct, ""))
    held = option.of_optional(struct.id_data).to_result_with(lambda: Fault.of(Reason.ABSENT, struct, member=bpy.types.ID))
    return combined(held, bpy_call(struct, struct.path_from_id)).outcome


def _beneath(curves: Iterable[bpy.types.FCurve] | None, prefix: str, /) -> tuple[tuple[bpy.types.FCurve, str], ...]:
    """Lists the F-curves on the struct at a path and on what it holds, each with the rest of its path."""
    return tuple(
        (curve, rest.removeprefix("."))
        for curve in (() if curves is None else curves)
        if curve.data_path.startswith(prefix)
        for rest in (curve.data_path.removeprefix(prefix),)
        if not prefix or rest.startswith((".", "["))
    )


def _staged(path: str, /) -> str:
    return f'{path}["copy"]'


def _joined(prefix: str, rest: str, /) -> str:
    return f"{prefix}{rest}" if not prefix or rest.startswith("[") else f"{prefix}.{rest}"


# --- [SAMPLING]


def numeric_value(owner: BpyStruct, path: RnaPath, /) -> Outcome[float]:
    """Reads a numeric scalar, array element, or enum value from the supplied RNA struct."""
    return Descriptor.located(owner, path).bind(lambda found: _numeric(*found).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member=rna(path))))


def _numeric(owner: RnaOwner, descriptor: Descriptor, /) -> Option[float]:
    match descriptor.prop:
        case bpy.types.EnumProperty(is_enum_flag=False, enum_items=items):
            return option.of_optional(items.get(str(descriptor.read(owner)))).map(lambda item: float(item.value))
        case bpy.types.BoolProperty() | bpy.types.IntProperty() | bpy.types.FloatProperty() if isinstance(value := descriptor.read(owner), bool | int | float):
            return Some(float(value))
        case _:
            return NOTHING


def sample(owner: BpyStruct, path: RnaPath, frames: Iterable[float], proposed: Option[float] = NOTHING, *, slot: bpy.types.ActionSlot | None = None) -> Outcome[tuple[float, ...]]:
    """Reads a slot's F-curve in Action time, falling back to the proposed or live value for an unkeyed member."""
    held = tuple(frames)
    absent = partial(Fault.of, Reason.ABSENT, owner, member=rna(path))

    def projected(struct: RnaOwner, prop: bpy.types.Property, values: NDArray[numpy.float32]) -> Outcome[tuple[float, ...]]:
        match prop:
            case bpy.types.BoolProperty():
                samples = values > (numpy.float32(1) - numpy.spacing(numpy.float32(1)))
            case bpy.types.IntProperty():
                samples = numpy.trunc(values.astype(numpy.float64)).clip(prop.hard_min, prop.hard_max)
            case bpy.types.FloatProperty():
                samples = values.clip(*float_bounds(struct, prop))
            case bpy.types.EnumProperty():
                samples = numpy.trunc(values)
            case _:
                return Error(Fault.of(Reason.OUTSIDE, prop, member=rna(path)))
        return Ok(tuple(map(float, samples)))

    def sample(struct: RnaOwner, descriptor: Descriptor) -> Outcome[tuple[float, ...]]:
        def curve(block: bpy.types.ID, name: str, index: int) -> bpy.types.FCurve | None:
            held_curves = _curves(block, slot)
            return held_curves.find(name, index=index) if held_curves is not None else None

        return (
            _addressed(struct, descriptor)
            .bind(lambda found: option.of_optional(curve(*found)))
            .map(lambda found: projected(struct, descriptor.prop, numpy.fromiter(map(found.evaluate, held), dtype=numpy.float32, count=len(held))))
            .default_with(lambda: proposed.or_else_with(lambda: _numeric(struct, descriptor)).to_result_with(absent).map(lambda value: (value,) * len(held)))
        )

    try:
        return Descriptor.located(owner, path).bind(lambda found: sample(*found) if bool(found[1].coordinates) == bool(Descriptor.dimensions(found[1].prop)) else Error(absent()))
    except (ReferenceError, RuntimeError, TypeError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, owner, error, member=rna(path)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Animation", "Driver", "FModifier", "Keyframes", "animate", "clear_animation", "clear_keyframes", "copy_animation", "numeric_value", "sample"]
