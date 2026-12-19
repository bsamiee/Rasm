"""Authoring and direct sampling of RNA channels in slotted actions and drivers."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import starmap
from types import MappingProxyType
from typing import TYPE_CHECKING

import bpy
from bpy_extras import anim_utils
from expression import Error, NOTHING, Ok, Option, option
from expression.collections import seq
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Case

from ...errors import HostReason
from ..ids.ownership import retained
from .descriptors import Descriptor, differing, Value, written
from .paths import id_path, Native, rna, RnaPath, Struct, struct_at
from .snapshots import assigned

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class Keys(Case, frozen=True, kw_only=True):
    """Desired frame and value pairs. A duplicate float32 frame takes its last value."""

    points: tuple[tuple[float, float], ...]


class Driven(Case, frozen=True, kw_only=True):
    """Driver members and one member mapping per variable in native order."""

    values: Mapping[RnaPath, Value] = MappingProxyType({})
    variables: tuple[Mapping[RnaPath, Value], ...] = ()


class Modifier(msgspec.Struct, frozen=True, kw_only=True):
    """F-curve modifier type and desired members."""

    kind: "rna_enums.FmodifierTypeItems"
    values: Mapping[RnaPath, Value] = MappingProxyType({})


class Animation(msgspec.Struct, frozen=True, kw_only=True):
    """Desired animation for a scalar member or one array element in an ID's assigned slot or drivers."""

    path: RnaPath
    source: Keys | Driven
    modifiers: tuple[Modifier, ...] = ()

    def apply(self, block: bpy.types.ID) -> Outcome[bool]:
        """Reconciles content in the addressed slot or drivers, keeping retained keys, variables, and compatible modifiers."""

        def apply(owner: bpy.types.ID, path: str, index: int) -> Outcome[bool]:
            refused = partial(Fault.of, HostReason.REFUSED, owner, member=path)

            def update(curve: bpy.types.FCurve) -> Outcome[bool]:
                content = _keyed(owner, curve, self.source) if isinstance(self.source, Keys) else _driven(curve, self.source)
                return content.bind(lambda changed: _modified(curve, self.modifiers).map(lambda mods: changed | mods)).bind(
                    lambda changed: written(curve, ("mute",), value=False).map(lambda mute: changed | mute.is_some())
                )

            try:
                with ExitStack() as rollback:
                    data = struct_at(owner, ("animation_data",), bpy.types.AnimData).to_optional()
                    if data is None:
                        data = owner.animation_data_create()
                        if data is None:
                            return Error(Fault.of(Reason.ABSENT, owner, member=owner.animation_data_create.__name__))
                        rollback.callback(owner.animation_data_clear)
                    held = _curves(data, self.source)
                    curve = held.find(path, index=index) if held is not None else None
                    if curve is not None:
                        return retained(update(curve), rollback)
                    match self.source:
                        case Keys():
                            action = data.action
                            if action is None:
                                action = bpy.data.actions.new(f"{owner.name}Action")
                                rollback.callback(bpy.data.actions.remove, action)
                                data.action = action
                            curve = action.fcurve_ensure_for_datablock(owner, path, index=index)
                        case Driven():
                            curve = data.drivers.new(path, index=index)
                    created = _curves(data, self.source)
                    if created is not None:
                        rollback.callback(lambda: created.remove(curve))
                    return retained(update(curve).map(lambda _: True), rollback)
            except (AttributeError, ReferenceError, RuntimeError, TypeError, ValueError) as error:
                return Error(refused(error))

        return _channel(block, self.path).bind(lambda found: apply(*found))

    def clear(self, block: bpy.types.ID) -> Outcome[None]:
        """Removes the addressed F-curve from its assigned slot or driver collection."""
        return _channel(block, self.path).bind(lambda found: _cleared(*found, self.source))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _addressed(owner: Native, descriptor: Descriptor, /) -> Option[tuple[bpy.types.ID, str, int]]:
    """Returns an animatable member's native ID, property path and flat channel index."""
    match owner:
        case bpy.types.bpy_struct(id_data=bpy.types.ID() as block) if descriptor.prop.is_animatable and bool(descriptor.coordinates) == bool(Descriptor.dimensions(descriptor.prop)):
            return id_path(owner).map(lambda path: (block, rna((*path, descriptor.prop.identifier)), descriptor.index.default_value(0)))
        case _:
            return NOTHING


def _channel(owner: Native, path: RnaPath, /) -> Outcome[tuple[bpy.types.ID, str, int]]:
    return Descriptor.located(owner, path).bind(lambda found: _addressed(*found).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member=rna(path))))


def _curves(data: bpy.types.AnimData | None, source: Keys | Driven | None, /) -> bpy.types.ActionChannelbagFCurves | bpy.types.AnimDataDrivers | None:
    match data, source:
        case None, _:
            return None
        case bpy.types.AnimData(drivers=drivers), Driven():
            return drivers
        case _:
            bag = anim_utils.animdata_get_channelbag_for_assigned_slot(data)
            return bag.fcurves if bag is not None else None


def _cleared(owner: bpy.types.ID, path: str, index: int, source: Keys | Driven, /) -> Outcome[None]:
    held = _curves(struct_at(owner, ("animation_data",), bpy.types.AnimData).to_optional(), source)
    try:
        if held is not None and (curve := held.find(path, index=index)) is not None:
            held.remove(curve)
    except (ReferenceError, RuntimeError) as error:
        return Error(Fault.of(HostReason.REFUSED, owner, error, member=path))
    return Ok(None)


def _keyed(owner: bpy.types.ID, curve: bpy.types.FCurve, source: Keys, /) -> Outcome[bool]:
    """Reconciles exact float32 time and value while preserving metadata at retained times."""
    co = bpy.types.Keyframe.bl_rna.properties["co"]
    frames = curve.keyframe_points
    if curve.sampled_points:
        return Error(Fault.of(Reason.UNMET, curve, member=curve.convert_to_keyframes.__name__))
    with numpy.errstate(over="ignore"):
        coordinates = numpy.asarray(source.points, dtype=numpy.float32)
    if not numpy.isfinite(coordinates).all():
        return Error(Fault.of(Reason.OUTSIDE, curve, member=co.identifier))
    desired: dict[float, float] = dict(coordinates.tolist())
    buffer = numpy.empty((len(frames), 2), dtype=numpy.float32)
    frames.foreach_get(co.identifier, buffer.ravel())
    current: dict[float, tuple[int, float]] = {frame: (index, value) for index, (frame, value) in enumerate(buffer.tolist())}
    retained_keys = {index: (frame, value) for frame, value in desired.items() if (found := current.get(frame)) is not None for index, _ in (found,)}
    removed = tuple(index for index in reversed(range(len(frames))) if index not in retained_keys)
    added = tuple((frame, value) for frame, value in desired.items() if frame not in current)
    changed = tuple((index, pair) for index, pair in retained_keys.items() if pair[1] != current[pair[0]][1])

    def placed(row: tuple[int, tuple[float, float]]) -> None:
        frames[row[0]].co_ui = Vector(row[1])

    if not (removed or added or changed):
        return Ok(False)
    seq.iter(placed)(changed)
    if len(removed) == len(frames) and removed:
        frames.clear()
    else:
        seq.iter(lambda index: frames.remove(frames[index], fast=True))(removed)
    if added:
        frames.add(len(added))
        positions = (*tuple(retained_keys[index] for index in sorted(retained_keys)), *added)
        frames.foreach_set(co.identifier, numpy.asarray(positions, dtype=numpy.float32).ravel())
    curve.update_autoflags(owner)
    curve.update()
    return Ok(True)


def _changed_members(owner: Struct, values: Mapping[RnaPath, Value], /) -> Outcome[bool]:
    return assigned(owner, changes).map(lambda _: bool(changes)) if (changes := differing(owner, values)) else Ok(False)


def _driven(curve: bpy.types.FCurve, source: Driven, /) -> Outcome[bool]:
    def reconcile(driver: bpy.types.Driver) -> Outcome[bool]:
        held = tuple(driver.variables)
        name = ("name",)
        keep = next((index for index, (item, row) in enumerate(zip(held, source.variables)) if row.get(name, item.name) != item.name), min(len(held), len(source.variables)))

        def variable(index: int, row: Mapping[RnaPath, Value]) -> Outcome[bool]:
            item = held[index] if index < keep else driver.variables.new()
            kind = ("type",)
            selection = _changed_members(item, {kind: row[kind]}) if kind in row else Ok(False)
            return selection.bind(lambda changed: _changed_members(item, {path: value for path, value in row.items() if path != kind}).map(lambda rest: changed | rest))

        def placed() -> Outcome[bool]:
            seq.iter(driver.variables.remove)(held[keep:])
            return accumulated(starmap(variable, enumerate(source.variables))).map(lambda updates: keep != len(held) or keep != len(source.variables) or any(updates))

        return _changed_members(driver, source.values).bind(lambda changed: placed().map(lambda variables: changed | variables))

    return option.of_optional(curve.driver).to_result_with(lambda: Fault.of(Reason.ABSENT, curve, member="driver")).bind(reconcile)


def _modified(curve: bpy.types.FCurve, desired: tuple[Modifier, ...], /) -> Outcome[bool]:
    held = tuple(curve.modifiers)
    keep = next((index for index, (modifier, row) in enumerate(zip(held, desired)) if modifier.type != row.kind), min(len(held), len(desired)))

    def added(row: Modifier) -> Outcome[bool]:
        return (
            option
            .of_optional(curve.modifiers.new(row.kind))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, curve.modifiers, member=row.kind))
            .bind(lambda made: assigned(made, row.values).map(lambda _: True))
        )

    seq.iter(curve.modifiers.remove)(held[keep:])
    return accumulated((*(_changed_members(modifier, row.values) for modifier, row in zip(held[:keep], desired)), *map(added, desired[keep:]))).map(lambda changes: keep < len(held) or any(changes))


def sampled(owner: Struct, path: RnaPath, frames: Iterable[float], proposed: Option[float] = NOTHING) -> Outcome[tuple[float, ...]]:
    """Reads the assigned action channel in curve time, falling back to the proposed or live value for an unkeyed member."""
    held = tuple(frames)
    absent = partial(Fault.of, Reason.ABSENT, owner, member=rna(path))

    def projected(prop: bpy.types.Property, values: NDArray[numpy.float32]) -> Outcome[tuple[float, ...]]:
        match prop:
            case bpy.types.BoolProperty():
                return Ok(tuple(map(float, values > (numpy.float32(1) - numpy.spacing(numpy.float32(1))))))
            case bpy.types.IntProperty():
                return Ok(tuple(map(float, numpy.trunc(values.astype(numpy.float64)).clip(prop.hard_min, prop.hard_max))))
            case bpy.types.FloatProperty():
                return Ok(tuple(map(float, values.clip(prop.hard_min, prop.hard_max))))
            case bpy.types.EnumProperty():
                return Ok(tuple(map(float, numpy.trunc(values))))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, prop, member=rna(path)))

    def sample(struct: Native, descriptor: Descriptor) -> Outcome[tuple[float, ...]]:
        def curve(block: bpy.types.ID, name: str, index: int) -> bpy.types.FCurve | None:
            held_curves = _curves(struct_at(block, ("animation_data",), bpy.types.AnimData).to_optional(), None)
            return held_curves.find(name, index=index) if held_curves is not None else None

        def stored() -> Outcome[float]:
            match descriptor.prop:
                case bpy.types.EnumProperty(is_enum_flag=False, enum_items=items):
                    return option.of_optional(items.get(str(descriptor.read(struct)))).map(lambda item: float(item.value)).to_result_with(absent)
                case bpy.types.BoolProperty() | bpy.types.IntProperty() | bpy.types.FloatProperty():
                    return Ok(float(numpy.asarray(descriptor.read(struct), numpy.float64).item()))
                case _:
                    return Error(absent())

        return (
            _addressed(struct, descriptor)
            .bind(lambda found: option.of_optional(curve(*found)))
            .map(lambda found: projected(descriptor.prop, numpy.asarray(tuple(map(found.evaluate, held)), dtype=numpy.float32)))
            .default_with(lambda: proposed.map(Ok).default_with(stored).map(lambda value: (value,) * len(held)))
        )

    return Descriptor.located(owner, path).bind(lambda found: sample(*found) if bool(found[1].coordinates) == bool(Descriptor.dimensions(found[1].prop)) else Error(absent()))
