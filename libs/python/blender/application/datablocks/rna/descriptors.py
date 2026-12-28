"""The definition, location, bounds, and typed access of an RNA property."""

from base64 import b64encode
from collections.abc import Callable, Iterator
from functools import partial
import inspect
from itertools import chain
import math
from operator import length_hint
import os
from pathlib import Path
from typing import Annotated, Final, overload, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, snd, Some, try_downcast
from expression.extra.result import catch
import msgspec
import numpy

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.paths import element, joined, prefixes, split
from rasm.datablocks.rna.structs import (
    bpy_type,
    BpyStruct,
    collection_items,
    context_member,
    defined,
    definition_at,
    disabled,
    effective,
    is_collection,
    property_at,
    rna_definition,
    RnaOwner,
    struct_at,
    target_type,
)
from rasm.datablocks.rna.values import DTYPES, float_bounds, is_stored, scalar_value, storable_floats, storable_text, Value
from rasm.records.faults import converted_value, Fault, Outcome, Reason, typed

# --- [VALUES] ---------------------------------------------------------------------------

SCRIPTS: Final = tuple(map(Path, bpy.utils.script_paths(use_user=False, user_pref=False, use_system_environment=False)))
_UNSAVED = frozenset((*bpy.types.ID.bl_rna.properties.values(), bpy.types.ColorManagedViewSettings.bl_rna.properties["white_balance_whitepoint"]))

# --- [TYPES] ----------------------------------------------------------------------------


class Descriptor[P: bpy.types.Property = bpy.types.Property](msgspec.Struct, frozen=True, kw_only=True):
    """Property of a root type at a data path, with the RNA definition a live owner is not needed for."""

    root: type[RnaOwner]
    prop: P
    owner: str = ""
    coordinates: tuple[int, ...] = ()

    # --- [RESOLUTION]

    @property
    def path(self) -> str:
        """Data path from root to property with element coordinates."""
        return element(self.member, self.coordinates)

    @property
    def name(self) -> str:
        """Property with element coordinates, its path from the struct holding it."""
        return element(self.prop.identifier, self.coordinates)

    @property
    def member(self) -> str:
        """Data path from root to property, element coordinates left out, the path an F-curve or driver names."""
        return joined(self.owner, self.prop.identifier)

    @property
    def whole(self) -> "Descriptor":
        """The outermost curve or collection holding the property, else the property without an array index."""
        own: Descriptor = Descriptor(root=self.root, owner=self.owner, prop=self.prop)
        return next((found for prefix in prefixes(self.owner) for found in Descriptor.resolve(self.root, prefix, bpy.types.Property).to_option().to_list() if found.compound), own)

    @property
    def array_index(self) -> Option[int]:
        """Flat RNA array index for a component, absent for the whole property."""
        return Some(self.coordinates).filter(bool).map(lambda at: int(numpy.ravel_multi_index(at, self.dimensions(self.prop))))

    @staticmethod
    def resolve[K: bpy.types.Property](root: type[RnaOwner] | RnaOwner, path: str, kind: type[K]) -> Outcome["Descriptor[K]"]:
        """Resolve a property by path and require the requested RNA type."""
        if not is_definition(root):
            return Descriptor.located(root, path, kind).map(snd)
        match next(((definition, parts) for parts in split(path).to_list() for definition in definition_at(root, parts[0]).to_list()), None):
            case definition, parts:
                return Descriptor._member(root, definition, parts, kind)
            case _:
                return Error(Fault.of(Reason.ABSENT, root, member=path))

    @staticmethod
    def of[K: bpy.types.Property](root: type[BpyStruct], path: str, kind: type[K]) -> "Descriptor[K]":
        """Resolves a definition every host build declares, raising `LookupError` holding the fault text when missing."""
        match Descriptor.resolve(root, path, kind):
            case Ok(found):
                return found
            case Error(faults):
                raise LookupError("\n".join(fault.message for fault in faults))

    @staticmethod
    @overload
    def located(root: RnaOwner, path: str) -> "Outcome[tuple[RnaOwner, Descriptor]]": ...
    @staticmethod
    @overload
    def located[K: bpy.types.Property](root: RnaOwner, path: str, kind: type[K]) -> "Outcome[tuple[RnaOwner, Descriptor[K]]]": ...
    @staticmethod
    def located(root: RnaOwner, path: str, kind: type[bpy.types.Property] = bpy.types.Property) -> "Outcome[tuple[RnaOwner, Descriptor]]":
        """Locate the live holder and property along a path, including properties declared on a collection."""
        found = ((holder, definition, parts) for parts in split(path).to_list() for holder in struct_at(root, parts[0]).to_list() for definition in defined(holder).to_list())
        match next(found, None):
            case holder, definition, parts:
                return Descriptor._member(type(root), definition, parts, kind).map(lambda descriptor: (holder, descriptor))
            case _:
                return Error(Fault.of(Reason.ABSENT, root, member=path))

    @staticmethod
    def _member[K: bpy.types.Property](root: type[RnaOwner], definition: bpy.types.Struct, parts: tuple[str, str, tuple[int, ...]], kind: type[K], /) -> "Outcome[Descriptor[K]]":
        owner, name, coordinates = parts

        def within(prop: bpy.types.Property) -> bool:
            return not coordinates or (len(coordinates) == len(dimensions := Descriptor.dimensions(prop)) and all(0 <= coordinate < size for coordinate, size in zip(coordinates, dimensions)))

        path = joined(owner, element(name, coordinates))
        return (
            option
            .of_optional(try_downcast(bpy.types.Property, definition.properties.get(name)))
            .filter(within)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, root, member=path))
            .bind(lambda prop: typed(kind, path, prop).map(lambda member: Descriptor(root=root, owner=owner, prop=member, coordinates=coordinates)))
        )

    @staticmethod
    def saved(
        root: type[RnaOwner] | RnaOwner, where: Callable[[bpy.types.Property], bool] = lambda _: True, *, owned: Callable[[str], bool] = lambda _: False, inactive: bool = False
    ) -> "tuple[Descriptor, ...]":
        """List enabled properties stored in the file, excluding identity, hidden and dynamically registered properties."""
        held, kind = rna_definition(root), root if is_definition(root) else type(root)
        live = None if is_definition(root) or is_collection(root) else root
        unavailable = {prop.identifier for prop in disabled(live)} if live is not None and not inactive else set()
        if isinstance(live, bpy.types.ColorManagedViewSettings) and live.white_balance_temperature == 0.0:
            unavailable.add("white_balance_temperature")

        def declared(prop: bpy.types.Property) -> bool:
            match getattr(kind, prop.identifier, None):
                case bpy.props._PropertyDeferred(keywords={"type": type() as group}):
                    return owned(prop.identifier) or catch(inspect.getfile, exception=TypeError)(group).map(lambda file: any(map(Path(file).is_relative_to, SCRIPTS))).default_value(value=False)
                case bpy.props._PropertyDeferred():
                    return owned(prop.identifier)
                case _:
                    return True

        return tuple(
            Descriptor(root=kind, prop=prop)
            for prop in held.properties
            if not (prop.is_hidden or prop.is_skip_save or prop.is_deprecated or prop.is_registered or prop.is_registered_optional or prop == held.name_property or prop in _UNSAVED)
            and declared(prop)
            and not (live is not None and isinstance(prop, bpy.types.PointerProperty) and prop.is_runtime and not is_stored(live, prop.identifier))
            and prop.identifier not in unavailable
            and where(prop)
        )

    def owner_of(self, context: RnaOwner, item: Option[RnaOwner] = NOTHING, *, inactive: bool = False) -> Option[RnaOwner]:
        """Returns live property owner from item, root, or context."""
        match item.filter(lambda value: isinstance(value, self.root)).default_value(context):
            case start if isinstance(start, self.root):
                found: Option[RnaOwner] = Some(start)
            case bpy.types.Context() as start:
                found = context_member(start, self.root).to_option()
            case _:
                found = NOTHING
        return found.bind(lambda value: struct_at(value, self.owner)).filter(
            lambda owner: defined(owner).filter(lambda held: try_downcast(bpy.types.Property, held.properties.get(self.prop.identifier)) == self.prop).is_some() and (inactive or effective(owner))
        )

    def leaves(self, compound: tuple[type[BpyStruct], ...] = (), entered: frozenset[str] = frozenset()) -> "tuple[Descriptor[P] | Descriptor, ...]":
        """Expands a setting into the leaf members a snapshot captures, keeping `compound` pointers whole."""
        prop = self.prop
        if isinstance(prop, bpy.types.PointerProperty) and (kind := target_type(prop)) is not None:
            if issubclass(kind, compound):
                return (self,)
            if prop.is_readonly and not issubclass(kind, bpy.types.ID):
                if kind.__name__ in entered:
                    return ()
                ancestors = entered | {kind.__name__}
                return tuple(leaf for found in Descriptor.saved(kind) for leaf in Descriptor(root=self.root, owner=self.path, prop=found.prop).leaves(compound, ancestors))
        return (self,) if self.valued() or not entered else ()

    # --- [DEFINITIONS]

    @property
    def compound(self) -> bool:
        """Whether the member only means something whole: a collection of structs, a curve mapping or a curve profile."""
        match self.prop:
            case bpy.types.CollectionProperty() as prop:
                kind = target_type(prop)
                return kind is None or not issubclass(kind, bpy.types.ID)
            case bpy.types.PointerProperty() as prop:
                kind = target_type(prop)
                return kind is not None and issubclass(kind, bpy.types.CurveMapping | bpy.types.CurveProfile)
            case _:
                return False

    def valued(self) -> bool:
        """Whether the member can be written and holds a value of its own, a data-block among them."""
        match self.prop:
            case bpy.types.CollectionProperty():
                return False
            case bpy.types.PointerProperty(is_readonly=False) as prop:
                return (kind := target_type(prop)) is not None and issubclass(kind, bpy.types.ID)
            case prop:
                return not prop.is_readonly

    @property
    def meta(self) -> msgspec.Meta:
        """Record constraint of the member: hard range of a number."""
        match self.prop:
            case bpy.types.IntProperty() | bpy.types.FloatProperty() as number:
                return msgspec.Meta(ge=number.hard_min, le=number.hard_max)
            case _:
                return msgspec.Meta()

    @staticmethod
    def dimensions(prop: bpy.types.Property) -> tuple[int, ...]:
        """Returns declared numeric array dimensions, empty for other properties."""
        match prop:
            case bpy.types.BoolProperty() | bpy.types.IntProperty() | bpy.types.FloatProperty() as array:
                return tuple(filter(None, array.array_dimensions))
            case _:
                return ()

    # --- [ACCESS]

    def array(self, owner: BpyStruct) -> "bpy.types.bpy_prop_array[bool | int | float]":
        """Returns the owner's uncoerced array of a numeric array member, raising `TypeError` for any other member."""
        held: object = property_at(owner, self.prop.identifier)
        if not _is_array(held):
            raise TypeError(held)
        return held

    def shape(self, owner: BpyStruct) -> tuple[int, ...]:
        """Returns live array dimensions, outer length read from the owner's uncoerced array."""
        return self._shape(owner, self.array(owner))

    def _shape(self, owner: BpyStruct, array: "bpy.types.bpy_prop_array[bool | int | float]") -> tuple[int, ...]:
        return (length_hint(array), *self.dimensions(rna_definition(owner).properties[self.prop.identifier])[1:])

    def read(self, owner: RnaOwner) -> Value:
        """Returns scalar, flat array, element, enum identifiers, `IdName`, struct identifier, or None."""
        return portable(self.live(owner))

    def live(self, owner: RnaOwner) -> Value | BpyStruct:
        """Returns the member's value as `read` holds it, a pointer's struct itself in place of its `IdName` or identifier."""
        name = self.prop.identifier
        struct = None if is_collection(owner) else owner
        match self.prop:
            case bpy.types.EnumProperty(is_enum_flag=True):
                return tuple(sorted(msgspec.convert(getattr(owner, name), frozenset[str])))
            case bpy.types.PointerProperty():
                match struct_at(owner, name).to_optional():
                    case bpy.types.bpy_prop_collection() as other:
                        raise TypeError(other)
                    case held:
                        return held
            case bpy.types.BoolProperty(is_array=True) | bpy.types.IntProperty(is_array=True) | bpy.types.FloatProperty(is_array=True) if struct is not None and self.coordinates:
                return scalar_value(struct.path_resolve(element(name, self.coordinates)))
            case bpy.types.IntProperty(is_array=True) | bpy.types.FloatProperty(is_array=True) as prop if struct is not None:
                array = self.array(struct)
                buffer: numpy.ndarray[tuple[int], numpy.dtype[numpy.bool | numpy.int32 | numpy.float32]] = numpy.empty(math.prod(self._shape(struct, array)), DTYPES[type(prop)])
                array.foreach_get(buffer)
                return tuple[bool | int | float, ...](buffer.tolist())
            case bpy.types.BoolProperty(is_array=True):
                flags = numpy.asarray(getattr(owner, name), numpy.bool)
                return bool(flags[self.coordinates]) if self.coordinates else tuple(map(bool, flags.ravel()))
            case bpy.types.StringProperty(subtype="BYTE_STRING"):
                return msgspec.convert(msgspec.to_builtins(getattr(owner, name)), str)
            case _:
                return scalar_value(getattr(owner, name))

    def restorable(self, owner: RnaOwner) -> Option[Value | BpyStruct]:
        """Returns the live value where writing it back would hold, Nothing for an enum on no item or an empty pointer Blender never leaves empty."""
        match self.prop, self.live(owner):
            case (bpy.types.EnumProperty(is_enum_flag=False), "") | (bpy.types.PointerProperty(is_never_none=True), None):
                return NOTHING
            case _, value:
                return Some(value)

    def equal(self, held: Value | BpyStruct, desired: object) -> bool:
        """Compares floats by float32 bits, a data-block with the name a record keeps of it, other values exactly."""
        match self.prop, desired:
            case _, IdName() if isinstance(held, bpy.types.ID):
                return IdName.of(held) == desired
            case bpy.types.StringProperty(subtype="BYTE_STRING"), bytes():
                return held == b64encode(desired).decode("ascii")
            case bpy.types.StringProperty(), bytes():
                return held == os.fsdecode(desired)
            case bpy.types.FloatProperty() as prop, _:
                return (
                    converted_value(float | tuple[float, ...], prop, desired)
                    .map(lambda number: numpy.array_equal(numpy.asarray(held, numpy.float32).view(numpy.uint32), numpy.asarray(number, numpy.float32).view(numpy.uint32)))
                    .default_value(value=False)
                )
            case _:
                return held == desired

    def write(self, owner: RnaOwner, value: Value | bytes | BpyStruct) -> Outcome[Option[Value | BpyStruct]]:
        """Assign the native property and return its prior value only when the write changes it."""
        prior = self.live(owner)
        if self.equal(prior, value):
            return Ok(NOTHING)

        name = self.prop.identifier
        refused = partial(Fault.of, BlenderReason.REFUSED, f"{type(owner).__name__}.{self.path}")

        def prepared() -> Outcome[object]:
            match self.prop, value:
                case bpy.types.FloatProperty() as real, _:
                    limits = float_bounds(owner, real)
                    return converted_value(float | tuple[float, ...], real, value).bind(partial(storable_floats, real, limits=limits)).map(lambda target: target if target.ndim else float(target))
                case bpy.types.IntProperty() as integer, _:
                    bounded = Annotated[int, self.meta]
                    return converted_value(bounded | tuple[bounded, ...], integer, value)
                case bpy.types.StringProperty(subtype="BYTE_STRING") as text, str(encoded):
                    return converted_value(bytes, text, encoded).bind(partial(storable_text, text))
                case bpy.types.StringProperty() as text, str() | bytes() as content:
                    return storable_text(text, content)
                case bpy.types.EnumProperty(is_enum_flag=True), tuple(chosen):
                    return Ok(set(chosen))
                case bpy.types.PointerProperty(fixed_type=bpy.types.bpy_struct() as pointed), IdName() as identity:
                    return bpy_type(bpy.types.ID, pointed.identifier).bind(lambda kind: identity.resolve(kind).to_result_with(lambda: Fault.of(Reason.ABSENT, kind, member=identity.name)))
                case _:
                    return Ok(value)

        def placed(native: object) -> Outcome[None]:
            try:
                prop = self.prop
                if isinstance(prop, bpy.types.BoolProperty | bpy.types.IntProperty | bpy.types.FloatProperty) and prop.is_array and not is_collection(owner):
                    array = self.array(owner)
                    shape = self._shape(owner, array)
                    values = numpy.asarray(native, dtype=DTYPES[type(prop)]).reshape(shape[len(self.coordinates) :])
                    if self.coordinates:
                        current = numpy.array(array, DTYPES[type(prop)])
                        current[self.coordinates] = values
                        values = current
                    native = values.tolist()
                setattr(owner, name, native)
            except (AttributeError, TypeError, ValueError, ReferenceError) as error:
                return Error(refused(error))
            return Ok(None)

        return prepared().bind(placed).map(lambda _: Some(prior))

    def shown(self, value: Value) -> str:
        """Returns enum label or display text of stored value."""
        match self.prop, value:
            case bpy.types.EnumProperty(enum_items=items), str():
                return option.of_optional(items.get(value)).map(lambda item: item.name).default_value(value)
            case _, bool():
                return "on" if value else "off"
            case bpy.types.StringProperty(subtype="BYTE_STRING"), str():
                return repr(msgspec.convert(value, bytes))
            case _, str():
                return f'"{value}"'
            case _, IdName(name=block):
                return block
            case _, tuple(values):
                return ", ".join(self.shown(item) for item in values)
            case _, None:
                return "none"
            case _:
                return str(value)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _is_array(value: object, /) -> TypeIs["bpy.types.bpy_prop_array[bool | int | float]"]:
    """Distinguishes a live numeric array from any other member value."""
    return isinstance(value, bpy.types.bpy_prop_array)


def contents(
    source: RnaOwner, selection: tuple[Descriptor, ...] | None = None, /, *, owned: Callable[[str], bool] = lambda _: False, inactive: bool = False, indexed: bool = False
) -> dict[str, Value | BpyStruct]:
    """Reads a struct and all it holds, or the selected members alone.

    `indexed` reaches items by position and reads their names, for a collection whose items a write makes again.

    Returns:
        Each value by data path, and each collection by its length, without a struct reached a second time or a collection whose items hold nothing.
    """
    entered: set[tuple[int, str]] = set()

    def struct(holder: RnaOwner, path: str, /) -> Iterator[tuple[str, Value | BpyStruct]]:
        definition = rna_definition(holder)
        address = holder.as_pointer() if isinstance(holder, bpy.types.bpy_struct) else id(holder), definition.identifier
        if address not in entered:
            entered.add(address)
            name = definition.name_property if indexed else None
            named = () if name is None or name.is_readonly else (Descriptor(root=type(holder), prop=name),)
            for descriptor in (*named, *Descriptor.saved(holder, owned=owned, inactive=inactive)):
                yield from member(descriptor, holder, path)

    def member(descriptor: Descriptor, holder: RnaOwner, path: str, /, *, selected: bool = False) -> Iterator[tuple[str, Value | BpyStruct]]:
        prop, at = descriptor.prop, joined(path, element(descriptor.prop.identifier, descriptor.coordinates))
        match prop:
            case bpy.types.CollectionProperty() if descriptor.compound:
                items = collection_items(holder, prop, indexed=indexed)
                held = tuple(chain.from_iterable(struct(item, joined(at, step)) for step, item in items))
                if held or selected or not items:
                    yield at, len(items)
                    yield from held
            case bpy.types.PointerProperty(is_readonly=True):
                child, kind = getattr(holder, prop.identifier), target_type(prop)
                if child is not None and (kind is None or not issubclass(kind, bpy.types.ID)) and (inactive or effective(child)):
                    yield from struct(child, at)
            case _:
                yield from ((at, value) for value in (descriptor.restorable(holder).to_list() if descriptor.valued() else ()))

    if selection is None:
        return dict(struct(source, ""))
    return dict(row for descriptor in selection for holder in descriptor.owner_of(source, inactive=inactive).to_list() for row in member(descriptor, holder, descriptor.owner, selected=True))


def portable(value: Value | BpyStruct, /) -> Value:
    """Returns a value another file can hold: a data-block by its name, another struct by its type."""
    match value:
        case bpy.types.ID() as block:
            return IdName.of(block)
        case bpy.types.bpy_struct() as pointed:
            return rna_definition(pointed).identifier
        case held:
            return held


def is_definition(root: type[RnaOwner] | RnaOwner, /) -> TypeIs[type[RnaOwner]]:
    """Distinguishes a static RNA class from a live struct or collection."""
    return isinstance(root, type)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Descriptor"]
