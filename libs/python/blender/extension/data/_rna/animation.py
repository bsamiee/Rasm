"""RNA channel keyframes, drivers, modifiers, and sampling."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

import bpy
from bpy_extras import anim_utils
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records import accumulated, Case, Fault, joined, Outcome, Reason, typed

from .._lifecycle.reports import Refusal
from .descriptors import Descriptor, differing, DTYPES, Value, written
from .paths import id_data, id_path, rna, RnaPath, Struct, struct_at
from .snapshots import assigned

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type _Curves = bpy.types.ActionChannelbagFCurves | bpy.types.AnimDataDrivers

# --- [CONSTANTS] ------------------------------------------------------------------------

_CO: Final = Descriptor.of(bpy.types.Keyframe, ("co",), bpy.types.FloatProperty).prop

# --- [MODELS] ---------------------------------------------------------------------------


class Keys(Case, frozen=True, kw_only=True):
    """Keyframes as frame and value pairs."""

    points: tuple[tuple[float, float], ...]

    @staticmethod
    def curves(data: bpy.types.AnimData) -> Option[_Curves]:
        """Returns F-curves of the slot data animates, Nothing before an action and slot hold one."""
        return option.of_optional(anim_utils.animdata_get_channelbag_for_assigned_slot(data)).map(lambda bag: bag.fcurves)


class Driven(Case, frozen=True, kw_only=True):
    """Driver members and one member mapping per variable, each written through the snapshot writer.

    Values name `Driver` members (`type`, `expression`), variable mappings `DriverVariable` members and targets (`("targets", 0, "id")`).
    """

    values: Mapping[RnaPath, Value] = MappingProxyType({})
    variables: tuple[Mapping[RnaPath, Value], ...] = ()

    @staticmethod
    def curves(data: bpy.types.AnimData) -> Option[_Curves]:
        """Returns driver F-curves of data."""
        return Some(data.drivers)


class Modifier(msgspec.Struct, frozen=True, kw_only=True):
    """F-curve modifier type and property values."""

    kind: "rna_enums.FmodifierTypeItems"
    values: Mapping[RnaPath, Value] = MappingProxyType({})


class Animation(msgspec.Struct, frozen=True, kw_only=True):
    """Desired animation on one scalar member or array element under an ID, the element's coordinates ending its path."""

    # --- [STATE]

    path: RnaPath
    source: Keys | Driven
    modifiers: tuple[Modifier, ...] = ()

    # --- [RESOLUTION]

    def channel(self, block: bpy.types.ID) -> Outcome[tuple[Struct, Descriptor]]:
        """Returns the struct holding the animatable member and its descriptor, an array member taking one element alone."""
        match Descriptor.located(block, self.path):
            case Error(faults):
                return Error(faults)
            case Ok((struct, descriptor)) if (
                not isinstance(struct, bpy.types.bpy_prop_collection) and descriptor.prop.is_animatable and bool(descriptor.coordinates) == bool(Descriptor.dimensions(descriptor.prop))
            ):
                return Ok((struct, descriptor))
        return Error(Fault.of(Reason.ABSENT, block, member=rna(self.path)))

    # --- [CHANNELS]

    def apply(self, block: bpy.types.ID) -> Outcome[bool]:
        """Reconciles the channel on block, existing animation data (`animation_data_create` tags a depsgraph rebuild per call), F-curve, or driver kept and a missing one added at the host's `index=-1` for a scalar member.

        Args:
            block: ID the channel's owner sits under.

        Returns:
            Whether a key, driver, mute, or modifier value changed, refused faults of every host call accumulated.
        """
        refused = partial(Fault.of, Refusal.REFUSED, f"{block!r}.{rna(self.path)}")

        def keyed(points: NDArray[numpy.float32], curve: bpy.types.FCurve) -> Outcome[bool]:
            held = numpy.empty(len(curve.keyframe_points) * 2, numpy.float32)
            curve.keyframe_points.foreach_get(_CO.identifier, held)
            match numpy.array_equal(held.reshape(-1, 2), points):
                case True:
                    return Ok(False)
                case False:
                    curve.keyframe_points.clear()
                    curve.keyframe_points.add(len(points))
                    curve.keyframe_points.foreach_set(_CO.identifier, points.ravel())
                    curve.update_autoflags(block)
                    curve.update()
                    return Ok(True)

        def driven(source: Driven, curve: bpy.types.FCurve) -> Outcome[bool]:
            def variables(driver: bpy.types.Driver) -> Outcome[bool]:
                match len(driver.variables) == len(source.variables) and not any(map(differing, driver.variables, source.variables)):
                    case True:
                        return Ok(False)
                    case False:
                        seq.iter(driver.variables.remove)(tuple(driver.variables))
                        return accumulated(assigned(driver.variables.new(), row) for row in source.variables).map(lambda _: True)

            def drove(driver: bpy.types.Driver) -> Outcome[bool]:
                changed = bool(differing(driver, source.values))
                return assigned(driver, source.values).bind(lambda _: variables(driver)).map(lambda wrote: wrote | changed)

            return option.of_optional(curve.driver).to_result_with(partial(Fault.of, Reason.ABSENT, curve, member="driver")).bind(drove)

        def modified(curve: bpy.types.FCurve) -> Outcome[bool]:
            held = tuple(curve.modifiers)

            def added(row: Modifier) -> Outcome[None]:
                return (
                    catch(curve.modifiers.new, exception=TypeError)(row.kind)
                    .map_error(partial(Fault.of, Refusal.REFUSED, curve.modifiers))
                    .bind(lambda made: option.of_optional(made).to_result_with(partial(Fault.of, Reason.ABSENT, curve.modifiers, member=row.kind)))
                    .bind(lambda made: assigned(made, row.values))
                )

            return (
                Ok(False)
                if len(held) == len(self.modifiers) and all(modifier.type == row.kind and not differing(modifier, row.values) for modifier, row in zip(held, self.modifiers))
                else accumulated(catch(curve.modifiers.remove, exception=RuntimeError)(modifier).map_error(partial(Fault.of, Refusal.REFUSED, curve.modifiers)) for modifier in held)
                .bind(lambda _: accumulated(map(added, self.modifiers)))
                .map(lambda _: True)
            )

        def keyframed(data: bpy.types.AnimData, _struct: Struct, descriptor: Descriptor) -> Outcome[bpy.types.FCurve]:
            return (
                option
                .of_optional(data.action)
                .map(Ok)
                .default_with(
                    lambda: catch(bpy.data.actions.new, exception=RuntimeError)(f"{block.name}Action").map_error(refused).bind(lambda action: written(data, ("action",), action).map(lambda _: action))
                )
                .bind(lambda action: catch(action.fcurve_ensure_for_datablock, exception=RuntimeError)(block, rna(descriptor.member), index=descriptor.index.default_value(-1)).map_error(refused))
            )

        def driver(data: bpy.types.AnimData, struct: Struct, descriptor: Descriptor) -> Outcome[bpy.types.FCurve]:
            return (
                option
                .of_optional(data.drivers.find(rna(descriptor.member), index=descriptor.index.default_value(0)))
                .map(Ok)
                .default_with(
                    lambda: (
                        catch(struct.driver_add, exception=TypeError)(descriptor.prop.identifier, descriptor.index.default_value(-1))
                        .map_error(refused)
                        .bind(partial(typed, bpy.types.FCurve, rna(descriptor.path)))
                    )
                )
            )

        content: Outcome[Callable[[bpy.types.FCurve], Outcome[bool]]]
        curve_of: Callable[[bpy.types.AnimData, Struct, Descriptor], Outcome[bpy.types.FCurve]]
        match self.source:
            case Keys(points=points):
                content, curve_of = Descriptor.quantized(_CO, numpy.asarray(points, dtype=numpy.float64).reshape(-1, 2)).map(lambda held: partial(keyed, held)), keyframed
            case Driven() as source:
                content, curve_of = Ok(partial(driven, source)), driver

        return joined(
            lambda channel, content: (
                struct_at(block, ("animation_data",), bpy.types.AnimData)
                .or_else_with(lambda: option.of_optional(block.animation_data_create()))
                .to_result_with(partial(Fault.of, Reason.ABSENT, block, member="animation_data"))
                .bind(lambda data: curve_of(data, *channel))
                .bind(lambda curve: accumulated((content(curve), written(curve, ("mute",), value=False).map(lambda wrote: wrote.is_some()), modified(curve))).map(any))
            ),
            self.channel(block),
            content,
        )

    def clear(self, block: bpy.types.ID) -> Outcome[None]:
        """Removes the channel's F-curve or driver."""
        return self.channel(block).bind(
            lambda found: accumulated(
                catch(lambda: curves.remove(curve), exception=RuntimeError)().map_error(partial(Fault.of, Refusal.REFUSED, curves))
                for curves in struct_at(block, ("animation_data",), bpy.types.AnimData).bind(self.source.curves).to_list()
                for curve in option.of_optional(curves.find(rna(found[1].member), index=found[1].index.default_value(0))).to_list()
            ).map(lambda _: None)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def sampled(owner: Struct, path: RnaPath, frames: Iterable[float], proposed: Option[float] = NOTHING) -> Outcome[tuple[float, ...]]:
    """Samples the keyed channel of a member or element at frames, repeating the proposed or stored value when unkeyed.

    Args:
        owner: Struct the path starts from.
        path: RNA path to a scalar member or an array element.
        frames: Frames to sample.
        proposed: Value repeated for an unkeyed member, its stored value when Nothing.

    Returns:
        One value per frame, absent fault for a path naming no number or enum scalar.
    """
    held = tuple(frames)
    absent = partial(Fault.of, Reason.ABSENT, owner, member=rna(path))

    def projected(prop: bpy.types.Property, values: NDArray[numpy.float32]) -> Outcome[tuple[float, ...]]:
        match prop:
            case bpy.types.BoolProperty():
                return Ok(tuple(map(float, values > (numpy.float32(1) - numpy.spacing(numpy.float32(1))))))
            case bpy.types.IntProperty():
                return Ok(tuple(map(float, values.astype(numpy.int64).clip(prop.hard_min, prop.hard_max))))
            case bpy.types.FloatProperty():
                return Ok(tuple(map(float, values.clip(prop.hard_min, prop.hard_max))))
            case bpy.types.EnumProperty():
                return Ok(tuple(map(float, values.astype(numpy.int64))))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, rna(path), type(prop).__name__, member=", ".join(kind.__name__ for kind in DTYPES)))

    def curve(descriptor: Descriptor) -> Option[bpy.types.FCurve]:
        return (
            id_data(bpy.types.ID, owner)
            .bind(lambda block: struct_at(block, ("animation_data",), bpy.types.AnimData))
            .bind(Keys.curves)
            .bind(lambda curves: id_path(owner).bind(lambda base: option.of_optional(curves.find(rna((*base, *descriptor.member)), index=descriptor.index.default_value(0)))))
        )

    def stored(descriptor: Descriptor) -> Outcome[float]:
        match descriptor.prop:
            case bpy.types.EnumProperty(is_enum_flag=False, enum_items=items):
                return option.of_optional(items.get(str(descriptor.read(owner)))).map(lambda item: float(item.value)).to_result_with(absent)
            case bpy.types.BoolProperty() | bpy.types.IntProperty() | bpy.types.FloatProperty():
                return Ok(float(numpy.asarray(descriptor.read(owner), numpy.float64).item()))
            case _:
                return Error(absent())

    def sample(descriptor: Descriptor) -> Outcome[tuple[float, ...]]:
        return (
            curve(descriptor)
            .map(lambda keyed: projected(descriptor.prop, numpy.asarray(tuple(map(keyed.evaluate, held)), dtype=numpy.float32)))
            .default_with(lambda: proposed.map(Ok).default_with(lambda: stored(descriptor)).map(lambda value: tuple(value for _ in held)))
        )

    return (
        Descriptor
        .resolve(owner, path, bpy.types.Property)
        .filter_with(lambda descriptor: bool(descriptor.coordinates) == bool(Descriptor.dimensions(descriptor.prop)), lambda _: absent())
        .bind(sample)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Animation", "Driven", "Keys", "Modifier", "sampled"]
