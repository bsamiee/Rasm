"""Slotted actions, NLA placement, and RNA channel editing."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import takewhile
from math import floor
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
    """Desired animation for one scalar member or array element."""

    path: RnaPath
    source: Keys | Driven
    modifiers: tuple[Modifier, ...] = ()

    def apply(self, block: bpy.types.ID, *, slot: bpy.types.ActionSlot | None = None) -> Outcome[bool]:
        """Reconciles keys in the explicit or assigned slot, or drivers on the owning ID."""

        def edited(owner: bpy.types.ID, path: str, index: int, /) -> Outcome[bool]:
            try:
                with ExitStack() as rollback:
                    curve, created = _editable_curve(rollback, owner, path, index, self.source, slot)
                    changed = _keyed(owner, self.source, curve) if isinstance(self.source, Keys) else _driven(self.source, curve)
                    result = (
                        changed
                        .bind(lambda content: _modified(curve, self.modifiers).map(lambda modified: created | content | modified))
                        .bind(lambda modified: written(curve, ("mute",), value=False).map(lambda prior: modified | prior.is_some()))
                    )
                    return retained(result, rollback)
            except (AttributeError, ReferenceError, RuntimeError, TypeError, ValueError) as error:
                return Error(Fault.of(HostReason.REFUSED, owner, error, member=path))

        return _channel(block, self.path).bind(lambda addressed: edited(*addressed))

    def clear(self, block: bpy.types.ID, *, slot: bpy.types.ActionSlot | None = None) -> Outcome[None]:
        """Removes a curve from the explicit or assigned slot, or the ID's drivers."""
        return _channel(block, self.path).bind(lambda found: _cleared(*found, self.source, slot))


# --- [OPERATIONS] -----------------------------------------------------------------------


def placed(bindings: Mapping[bpy.types.ID, bpy.types.ActionSlot], /, *, frame: float, action_range: tuple[float, float] | None = None) -> Outcome[tuple[bpy.types.NlaStrip, ...]]:
    """Places slots on new NLA tracks with a shared source interval, extending single-frame poses by one frame."""
    if not bindings:
        return Ok(())
    try:
        sources = tuple((owner, slot, _slot_action(owner, slot)) for owner, slot in bindings.items())
        extents = tuple(action.frame_range[:] for action in dict.fromkeys(action for _, _, action in sources)) if action_range is None else (sorted(action_range),)
        start = min(bounds[0] for bounds in extents)
        end = max(bounds[1] for bounds in extents)
        end = start + 1 if start == end else end

        with ExitStack() as rollback:
            strips = tuple(_placed(rollback, owner, slot, action, frame, start, end) for owner, slot, action in sources)
            return retained(Ok(strips), rollback)
    except (ReferenceError, RuntimeError, TypeError, ValueError, OverflowError) as error:
        return Error(Fault.of(HostReason.REFUSED, tuple(bindings), error, member=bpy.types.NlaStrip.__name__))


def _placed(rollback: ExitStack, owner: bpy.types.ID, slot: bpy.types.ActionSlot, action: bpy.types.Action, frame: float, start: float, end: float, /) -> bpy.types.NlaStrip:
    tracks = _anim_data(owner, rollback).nla_tracks
    rollback.callback(setattr, tracks, "active", tracks.active)
    track = tracks.new()
    rollback.callback(tracks.remove, track)
    track.name = action.name
    strip = track.strips.new(action.name, floor(frame), action)
    strip.action_slot = slot
    strip.use_sync_length = False
    strip.extrapolation = "NOTHING"
    strip.action_frame_end = max(end, strip.action_frame_start)
    strip.action_frame_start = start
    strip.action_frame_end = end
    strip.frame_start_ui = frame
    return strip


def _anim_data(owner: bpy.types.ID, rollback: ExitStack, /) -> bpy.types.AnimData:
    if (data := struct_at(owner, ("animation_data",), bpy.types.AnimData).to_optional()) is not None:
        return data
    if (data := owner.animation_data_create()) is None:
        raise TypeError(owner)
    rollback.callback(owner.animation_data_clear)
    return data


def _slot_action(owner: bpy.types.ID, slot: bpy.types.ActionSlot, /) -> bpy.types.Action:
    if isinstance(action := slot.id_data, bpy.types.Action) and slot.target_id_type in {owner.id_type, "UNSPECIFIED"}:
        return action
    raise TypeError(slot, owner)


def _editable_curve(rollback: ExitStack, owner: bpy.types.ID, path: str, index: int, source: Keys | Driven, slot: bpy.types.ActionSlot | None, /) -> tuple[bpy.types.FCurve, bool]:
    match source, slot:
        case Driven(), None:
            curves = _anim_data(owner, rollback).drivers
        case Driven(), _:
            raise TypeError(slot, source)
        case Keys(), None:
            data = _anim_data(owner, rollback)
            if data.action_slot is None:
                return _assigned_curve(rollback, owner, data, path, index)
            curves = _slot_curves(rollback, owner, data.action_slot)
        case Keys(), bpy.types.ActionSlot():
            curves = _slot_curves(rollback, owner, slot)
    if (current := curves.find(path, index=index)) is not None:
        return current, False
    created = curves.new(path, index=index)
    rollback.callback(lambda: curves.remove(created))
    return created, True


def _slot_curves(rollback: ExitStack, owner: bpy.types.ID, slot: bpy.types.ActionSlot, /) -> bpy.types.ActionChannelbagFCurves:
    action = _slot_action(owner, slot)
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


def _assigned_curve(rollback: ExitStack, owner: bpy.types.ID, data: bpy.types.AnimData, path: str, index: int, /) -> tuple[bpy.types.FCurve, bool]:
    action = _assigned_action(owner, data, rollback)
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
    return curve, existing.get(data.action_slot_handle) is None


def _assigned_action(owner: bpy.types.ID, data: bpy.types.AnimData, rollback: ExitStack, /) -> bpy.types.Action:
    match data.action:
        case bpy.types.Action() as action:
            previous_identifier = data.last_slot_identifier
            prior_slots = frozenset(slot.handle for slot in action.slots)

            def restore_slot() -> None:
                data.action_slot = None
                data.last_slot_identifier = previous_identifier
                seq.iter(action.slots.remove)(tuple(slot for slot in action.slots if slot.handle not in prior_slots))

            rollback.callback(restore_slot)
            return action
        case _:
            action = bpy.data.actions.new(f"{owner.name}Action")
            rollback.callback(setattr, data, "last_slot_identifier", data.last_slot_identifier)
            rollback.callback(bpy.data.actions.remove, action)
            data.action = action
            return action


def _addressed(owner: Native, descriptor: Descriptor, /) -> Option[tuple[bpy.types.ID, str, int]]:
    """Returns an animatable member's native ID, property path and flat channel index."""
    match owner:
        case bpy.types.bpy_struct(id_data=bpy.types.ID() as block) if descriptor.prop.is_animatable and bool(descriptor.coordinates) == bool(Descriptor.dimensions(descriptor.prop)):
            return id_path(owner).map(lambda path: (block, rna((*path, descriptor.prop.identifier)), descriptor.index.default_value(0)))
        case _:
            return NOTHING


def _channel(owner: Native, path: RnaPath, /) -> Outcome[tuple[bpy.types.ID, str, int]]:
    return Descriptor.located(owner, path).bind(lambda found: _addressed(*found).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member=rna(path))))


def _curves(owner: bpy.types.ID, source: Keys | Driven | None, slot: bpy.types.ActionSlot | None, /) -> bpy.types.ActionChannelbagFCurves | bpy.types.AnimDataDrivers | None:
    match source, slot:
        case Driven(), bpy.types.ActionSlot():
            raise TypeError(slot, source)
        case _, bpy.types.ActionSlot():
            bag = anim_utils.action_get_channelbag_for_slot(_slot_action(owner, slot), slot)
        case _:
            data = struct_at(owner, ("animation_data",), bpy.types.AnimData).to_optional()
            if isinstance(source, Driven):
                return None if data is None else data.drivers
            bag = anim_utils.animdata_get_channelbag_for_assigned_slot(data)
    return None if bag is None else bag.fcurves


def _cleared(owner: bpy.types.ID, path: str, index: int, source: Keys | Driven, slot: bpy.types.ActionSlot | None, /) -> Outcome[None]:
    try:
        if (held := _curves(owner, source, slot)) is not None and (curve := held.find(path, index=index)) is not None:
            held.remove(curve)
    except (ReferenceError, RuntimeError, TypeError) as error:
        return Error(Fault.of(HostReason.REFUSED, owner, error, member=path))
    return Ok(None)


def _keyed(owner: bpy.types.ID, source: Keys, curve: bpy.types.FCurve, /) -> Outcome[bool]:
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
    retained_keys = {index: (frame, desired[frame]) for index, (frame, _) in enumerate(before) if frame in desired and current[frame] == index}
    removed = tuple(index for index in reversed(range(len(frames))) if index not in retained_keys)
    added = tuple((frame, value) for frame, value in desired.items() if frame not in current)
    changed = tuple((index, pair) for index, pair in retained_keys.items() if pair[1] != before[index][1])

    match removed, added, changed:
        case (), (), ():
            return Ok(False)
        case _:
            seq.iter(lambda row: setattr(frames[row[0]], "co_ui", Vector(row[1])))(changed)
            match removed:
                case ():
                    pass
                case _ if len(removed) == len(frames):
                    frames.clear()
                case _:
                    seq.iter(lambda index: frames.remove(frames[index], fast=True))(removed)
            match added:
                case ():
                    pass
                case _:
                    frames.add(len(added))
                    positions = (*retained_keys.values(), *added)
                    frames.foreach_set(co.identifier, numpy.asarray(positions, dtype=numpy.float32).ravel())
            curve.update_autoflags(owner)
            curve.update()
            return Ok(True)


def _changed_members(owner: Struct, values: Mapping[RnaPath, Value], /) -> Outcome[bool]:
    return assigned(owner, changes).map(lambda _: bool(changes)) if (changes := differing(owner, values)) else Ok(False)


def _reconciled[R, T](
    held: Iterable[T], desired: tuple[R, ...], matches: Callable[[T, R], bool], create: Callable[[R], Outcome[T]], update: Callable[[T, R], Outcome[bool]], remove: Callable[[T], None], /
) -> Outcome[bool]:
    live = tuple(held)
    keep = sum(1 for _ in takewhile(lambda pair: matches(*pair), zip(live, desired)))

    def added(row: R) -> Outcome[bool]:
        return create(row).bind(lambda item: update(item, row))

    seq.iter(remove)(live[keep:])
    return accumulated((*map(update, live[:keep], desired), *map(added, desired[keep:]))).map(lambda changes: keep != len(live) or keep != len(desired) or any(changes))


def _driven(source: Driven, curve: bpy.types.FCurve, /) -> Outcome[bool]:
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


def _modified(curve: bpy.types.FCurve, desired: tuple[Modifier, ...], /) -> Outcome[bool]:
    return _reconciled(
        curve.modifiers,
        desired,
        lambda modifier, row: modifier.type == row.kind,
        lambda row: option.of_optional(curve.modifiers.new(row.kind)).to_result_with(lambda: Fault.of(Reason.ABSENT, curve.modifiers, member=row.kind)),
        lambda modifier, row: _changed_members(modifier, row.values),
        curve.modifiers.remove,
    )


def sampled(owner: Struct, path: RnaPath, frames: Iterable[float], proposed: Option[float] = NOTHING, *, slot: bpy.types.ActionSlot | None = None) -> Outcome[tuple[float, ...]]:
    """Reads a slot's F-curve in Action time, falling back to the proposed or live value for an unkeyed member."""
    held = tuple(frames)
    absent = partial(Fault.of, Reason.ABSENT, owner, member=rna(path))

    def projected(prop: bpy.types.Property, values: NDArray[numpy.float32]) -> Outcome[tuple[float, ...]]:
        match prop:
            case bpy.types.BoolProperty():
                samples = values > (numpy.float32(1) - numpy.spacing(numpy.float32(1)))
            case bpy.types.IntProperty():
                samples = numpy.trunc(values.astype(numpy.float64)).clip(prop.hard_min, prop.hard_max)
            case bpy.types.FloatProperty():
                samples = values.clip(prop.hard_min, prop.hard_max)
            case bpy.types.EnumProperty():
                samples = numpy.trunc(values)
            case _:
                return Error(Fault.of(Reason.OUTSIDE, prop, member=rna(path)))
        return Ok(tuple(map(float, samples)))

    def sample(struct: Native, descriptor: Descriptor) -> Outcome[tuple[float, ...]]:
        def curve(block: bpy.types.ID, name: str, index: int) -> bpy.types.FCurve | None:
            held_curves = _curves(block, None, slot)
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
            .map(lambda found: projected(descriptor.prop, numpy.fromiter(map(found.evaluate, held), dtype=numpy.float32, count=len(held))))
            .default_with(lambda: proposed.map(Ok).default_with(stored).map(lambda value: (value,) * len(held)))
        )

    try:
        return Descriptor.located(owner, path).bind(lambda found: sample(*found) if bool(found[1].coordinates) == bool(Descriptor.dimensions(found[1].prop)) else Error(absent()))
    except (ReferenceError, RuntimeError, TypeError) as error:
        return Error(Fault.of(HostReason.REFUSED, owner, error, member=rna(path)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Animation", "Driven", "Keys", "Modifier", "placed", "sampled"]
