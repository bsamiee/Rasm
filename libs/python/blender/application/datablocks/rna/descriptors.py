"""One member of a struct, an RNA property or a custom property: where it is, what it can hold, and reading and writing it."""

from base64 import b64encode
from collections.abc import Callable
import inspect
import math
from operator import length_hint
import os
from pathlib import Path
from typing import Final, final, overload, TypeIs

import bpy
from expression import NOTHING, Ok, Option, option, snd, Some, try_downcast
from expression.extra.result import catch
from idprop.types import IDPropertyArray, IDPropertyGroup
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.paths import element, item, joined, prefixes, split
from rasm.datablocks.rna.structs import (
    bpy_type,
    BpyStruct,
    context_member,
    defined,
    definition_at,
    disabled,
    effective,
    is_collection,
    property_at,
    PropertyArray,
    rna_definition,
    RnaOwner,
    struct_at,
    target_type,
)
from rasm.datablocks.rna.values import Assignable, DTYPES, float_bounds, is_stored, scalar_value, snapshot_value, storable, Value
from rasm.records.faults import combined, converted_value, Outcome, present, typed
from rasm.records.transactions import unwrap

# --- [VALUES] ---------------------------------------------------------------------------

SCRIPTS: Final = tuple(map(Path, bpy.utils.script_paths(use_user=False, user_pref=False, use_system_environment=False)))
_UNSAVED = frozenset((
    *bpy.types.ID.bl_rna.properties.values(),
    bpy.types.ColorManagedViewSettings.bl_rna.properties["white_balance_whitepoint"],
    bpy.types.Scene.bl_rna.properties["render_keep_previous"],
))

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
    def identifier(self) -> str:
        """Path of the property from the struct holding it, element coordinates left out."""
        return self.prop.identifier

    @property
    def name(self) -> str:
        """Path of the property from the struct holding it."""
        return element(self.identifier, self.coordinates)

    @property
    def member(self) -> str:
        """Data path from root to property, element coordinates left out, the path an F-curve or driver names."""
        return joined(self.owner, self.identifier)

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
        """Resolves a property by path and requires the requested RNA type."""
        if not is_definition(root):
            return Descriptor.located(root, path, kind).map(snd)
        found = ((definition, parts) for parts in split(path).to_list() for definition in definition_at(root, parts[0]).to_list())
        return present(root, path, next(found, None)).bind(lambda at: Descriptor._member(root, *at, kind))

    @staticmethod
    def of[K: bpy.types.Property](root: type[BpyStruct], path: str, kind: type[K]) -> "Descriptor[K]":
        """Resolves a definition every host build declares, raising where it is missing."""
        return unwrap(Descriptor.resolve(root, path, kind))

    @staticmethod
    @overload
    def located(root: RnaOwner, path: str) -> "Outcome[tuple[RnaOwner, Descriptor]]": ...
    @staticmethod
    @overload
    def located[K: bpy.types.Property](root: RnaOwner, path: str, kind: type[K]) -> "Outcome[tuple[RnaOwner, Descriptor[K]]]": ...
    @staticmethod
    def located(root: RnaOwner, path: str, kind: type[bpy.types.Property] = bpy.types.Property) -> "Outcome[tuple[RnaOwner, Descriptor]]":
        """Locates the live holder and property along a path, including properties declared on a collection."""
        found = ((holder, definition, parts) for parts in split(path).to_list() for holder in struct_at(root, parts[0]).to_list() for definition in defined(holder).to_list())
        return present(root, path, next(found, None)).bind(lambda at: Descriptor._member(type(root), at[1], at[2], kind).map(lambda descriptor: (at[0], descriptor)))

    @staticmethod
    def _member[K: bpy.types.Property](root: type[RnaOwner], definition: bpy.types.Struct, parts: tuple[str, str | tuple[str], tuple[int, ...]], kind: type[K], /) -> "Outcome[Descriptor[K]]":
        owner, name, coordinates = parts

        def within(prop: bpy.types.Property) -> bool:
            return not coordinates or (len(coordinates) == len(dimensions := Descriptor.dimensions(prop)) and all(0 <= coordinate < size for coordinate, size in zip(coordinates, dimensions)))

        identifier = name if isinstance(name, str) else item(*name)
        path = joined(owner, element(identifier, coordinates))
        found = option.of_optional(try_downcast(bpy.types.Property, definition.properties.get(identifier))).filter(within)
        return present(root, path, found).bind(lambda prop: typed(kind, path, prop)).map(lambda prop: Descriptor(root=root, owner=owner, prop=prop, coordinates=coordinates))

    @staticmethod
    def saved(
        root: type[RnaOwner] | RnaOwner, where: Callable[[bpy.types.Property], bool] = lambda _: True, *, owned: Callable[[str], bool] = lambda _: False, inactive: bool = False
    ) -> "tuple[Descriptor, ...]":
        """Lists enabled properties stored in the file, excluding identity, hidden and dynamically registered properties."""
        held, kind = rna_definition(root), root if is_definition(root) else type(root)
        live = None if is_definition(root) or is_collection(root) else root
        unavailable = {prop.identifier for prop in disabled(live)} if live is not None and not inactive else set()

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

    def owner_of(self, context: RnaOwner, item: RnaOwner | None = None, *, inactive: bool = False) -> Option[RnaOwner]:
        """Returns the live struct holding the property, reached from the item where that is of the root type, else from the context or root given."""
        start = option.of_optional(item).filter(lambda held: isinstance(held, self.root)).default_value(context)
        found: Option[RnaOwner] = Some(start) if isinstance(start, self.root) else context_member(start, self.root).to_option() if isinstance(start, bpy.types.Context) else NOTHING
        return found.bind(lambda value: struct_at(value, self.owner)).filter(
            lambda owner: defined(owner).filter(lambda held: try_downcast(bpy.types.Property, held.properties.get(self.identifier)) == self.prop).is_some() and (inactive or effective(owner))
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

    @staticmethod
    def dimensions(prop: bpy.types.Property) -> tuple[int, ...]:
        """Returns declared numeric array dimensions, empty for other properties."""
        match prop:
            case bpy.types.BoolProperty() | bpy.types.IntProperty() | bpy.types.FloatProperty() as array:
                return tuple(filter(None, array.array_dimensions))
            case _:
                return ()

    # --- [ACCESS]

    def _array(self, owner: BpyStruct, /) -> tuple[PropertyArray[bool | int | float], tuple[int, ...]]:
        """Returns the owner's uncoerced array with its shape, raising `TypeError` for a member that is no array."""
        held: object = property_at(owner, self.identifier)
        if not _is_array(held):
            raise TypeError(held)
        return held, (length_hint(held), *self.dimensions(rna_definition(owner).properties[self.identifier])[1:])

    def read(self, owner: RnaOwner) -> Value:
        """Returns scalar, flat array, element, enum identifiers, `IdName`, struct identifier, or None."""
        return snapshot_value(self.live(owner))

    def live(self, owner: RnaOwner) -> Value | BpyStruct:
        """Returns the member's value as `read` holds it, a pointer's struct itself in place of its `IdName` or identifier, and a collection by its length, empty slots left out."""
        name = self.identifier
        struct = None if is_collection(owner) else owner
        match self.prop:
            case bpy.types.CollectionProperty():
                return sum(held is not None for held in getattr(owner, name))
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
                array, shape = self._array(struct)
                buffer: numpy.ndarray[tuple[int], numpy.dtype[numpy.bool | numpy.int32 | numpy.float32]] = numpy.empty(math.prod(shape), DTYPES[type(prop)])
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
        """Returns the live value where writing it back would hold, Nothing for an enum on no item, an empty pointer Blender never leaves empty, or a number outside the range it takes, as settings nobody turned on yet can hold 0."""
        match self.prop, self.live(owner):
            case (bpy.types.EnumProperty(is_enum_flag=False), "") | (bpy.types.PointerProperty(is_never_none=True), None):
                return NOTHING
            case bpy.types.IntProperty() | bpy.types.FloatProperty() as number, value:
                low, high = float_bounds(owner, number) if isinstance(number, bpy.types.FloatProperty) else (number.hard_min, number.hard_max)
                held = numpy.asarray(value)
                return Some(value) if numpy.all((held >= low) & (held <= high)) else NOTHING
            case _, value:
                return Some(value)

    def equal(self, held: Value | BpyStruct, desired: object) -> bool:
        """Compares floats by float32 bits, a data-block with the name a record keeps of it, other values exactly."""
        match self.prop, desired:
            case bpy.types.StringProperty(subtype=subtype), bytes() if subtype != "BYTE_STRING":
                return held == os.fsdecode(desired)
            case bpy.types.FloatProperty() as prop, _:
                return (
                    converted_value(float | tuple[float, ...], prop, desired)
                    .map(lambda number: numpy.array_equal(numpy.asarray(held, numpy.float32).view(numpy.uint32), numpy.asarray(number, numpy.float32).view(numpy.uint32)))
                    .default_value(value=False)
                )
            case _:
                return _alike(held, desired)

    def write(self, owner: RnaOwner, value: Assignable) -> Outcome[Option[Value | BpyStruct]]:
        """Assigns the native property and returns its prior value only when the write changes it. A collection has no value to assign."""
        prior = self.live(owner)
        if self.equal(prior, value):
            return Ok(NOTHING)

        def prepared() -> Outcome[object]:
            match self.prop, value:
                case bpy.types.FloatProperty() as real, _:
                    return storable(real, value, limits=float_bounds(owner, real)).map(lambda held: held if held.ndim else float(held))
                case bpy.types.IntProperty() as integer, _:
                    return storable(integer, value)
                case bpy.types.StringProperty(subtype="BYTE_STRING") as text, str():
                    return converted_value(bytes, text, value).bind(lambda raw: storable(text, raw))
                case bpy.types.StringProperty() as text, str() | bytes():
                    return storable(text, value)
                case bpy.types.EnumProperty(is_enum_flag=True), tuple():
                    return Ok(set(value))
                case bpy.types.PointerProperty(fixed_type=bpy.types.bpy_struct() as pointed), IdName():
                    return bpy_type(bpy.types.ID, pointed.identifier).bind(lambda kind: value.resolve(kind, data=bpy.data))
                case _:
                    return Ok(value)

        def placed(native: object) -> None:
            prop = self.prop
            if isinstance(prop, bpy.types.BoolProperty | bpy.types.IntProperty | bpy.types.FloatProperty) and prop.is_array and not is_collection(owner):
                array, shape = self._array(owner)
                values = numpy.asarray(native, dtype=DTYPES[type(prop)]).reshape(shape[len(self.coordinates) :])
                if self.coordinates:
                    current = numpy.array(array, DTYPES[type(prop)])
                    current[self.coordinates] = values
                    values = current
                native = values.tolist()
            setattr(owner, self.identifier, native)

        return prepared().bind(lambda native: bpy_call(f"{type(owner).__name__}.{self.path}", placed, native)).map(lambda _: Some(prior))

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


@final
class CustomProperty(msgspec.Struct, frozen=True):
    """Property a person or a script added to a struct, `["ik"]` in a data path, or one element of it."""

    key: str
    coordinates: tuple[int, ...] = ()

    @property
    def identifier(self) -> str:
        """Path of the property from the struct holding it, the element left out."""
        return item(self.key)

    @property
    def name(self) -> str:
        """Path of the property from the struct holding it."""
        return element(self.identifier, self.coordinates)

    @property
    def array_index(self) -> Option[int]:
        """Index of the element, absent for the whole property."""
        return Some(self.coordinates).filter(bool).map(lambda at: at[0])

    def live(self, holder: RnaOwner, /) -> Value | BpyStruct:
        """Returns the value, an array as a tuple and bytes in base64, as a descriptor reads a byte string."""
        match holder.get(self.key):
            case IDPropertyArray() as array:
                held = tuple(array.to_list())
                return held[self.coordinates[0]] if self.coordinates else held
            case bytes(raw):
                return b64encode(raw).decode("ascii")
            case bpy.types.ID() as block:
                return block
            case held:
                return scalar_value(held)

    def restorable(self, holder: RnaOwner, /) -> Option[Value | BpyStruct]:
        """Returns the live value, which a write can always put back."""
        return Some(self.live(holder))

    @staticmethod
    def equal(held: Value | BpyStruct, desired: object, /) -> bool:
        """Compares exactly, a data-block with the name a record keeps of it, and bytes with their base64."""
        return _alike(held, desired)

    def write(self, holder: RnaOwner, value: Assignable, /) -> Outcome[Option[Value | BpyStruct]]:
        """Writes a number in the type the property has, and has what a driver reads from it evaluated again."""
        prior = self.live(holder)

        def prepared() -> Outcome[object]:
            match holder.get(self.key), value:
                case bytes(), str():
                    return converted_value(bytes, self.name, value)
                case bpy.types.ID() as block, IdName():
                    return value.resolve(type(block))
                case _:
                    return Ok(type(prior)(value) if isinstance(prior, int | float) and isinstance(value, int | float) else value)

        def placed(struct: BpyStruct, native: object) -> None:
            if self.coordinates:
                struct.get(self.key)[self.coordinates[0]] = native
            else:
                struct[self.key] = native
            if (block := struct.id_data) is not None:
                block.update_tag()

        struct = present(holder, self.name, None if is_collection(holder) else holder)
        return combined(struct, prepared()).bind(lambda held, native: bpy_call(f"{type(holder).__name__}{self.name}", placed, held, native)).map(lambda _: Some(prior))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _is_array(value: object, /) -> TypeIs[PropertyArray[bool | int | float]]:
    """Distinguishes a live numeric array from any other member value."""
    return isinstance(value, bpy.types.bpy_prop_array)


def member_at(owner: RnaOwner, path: str, /) -> Option[tuple[RnaOwner, Descriptor | CustomProperty]]:
    """Finds the struct a path reaches and its member there, a custom property or one element of it among them."""

    def custom(place: str, name: str | tuple[str], coordinates: tuple[int, ...]) -> Option[tuple[RnaOwner, CustomProperty]]:
        def holds(struct: BpyStruct) -> bool:
            match bpy_call(struct, lambda: struct.get(key)).default_value(None):
                case IDPropertyArray() as array:
                    return not coordinates or (len(coordinates) == 1 and coordinates[0] < len(array))
                case IDPropertyGroup() | list() | None:
                    return False
                case _:
                    return not coordinates

        if isinstance(name, str):
            return NOTHING
        (key,) = name
        return struct_at(owner, place, bpy.types.bpy_struct).filter(holds).map(lambda struct: (struct, CustomProperty(key, coordinates)))

    return Descriptor.located(owner, path).to_option().or_else_with(lambda: split(path).bind(lambda parts: custom(*parts)))


def _alike(held: Value | BpyStruct, desired: object, /) -> bool:
    """Compares a data-block with the name a record keeps of it, and base64 text with the bytes it stands for."""
    match held, desired:
        case bpy.types.ID() as block, IdName():
            return IdName.of(block) == desired
        case str(), bytes(raw):
            return held == b64encode(raw).decode("ascii")
        case _:
            return held == desired


@overload
def member_values(owner: BpyStruct, collection: str, member: str | None = None, /) -> NDArray[numpy.float32 | numpy.int32 | numpy.bool_]: ...
@overload
def member_values[T: numpy.generic[object]](owner: BpyStruct, collection: str, member: str, dtype: type[T], /) -> NDArray[T]: ...
def member_values(owner: BpyStruct, collection: str, member: str | None = None, dtype: "type[numpy.generic[object]] | None" = None, /) -> "NDArray[numpy.generic[object]]":
    """Copies one numeric member of every item in a struct's collection at once.

    `mesh, "vertices", "co", numpy.float32` reads vertices, and `attribute, "data"` the values of an attribute in the type Blender keeps them in.

    Returns:
        A row for each item, `(vertices, 3)` for coordinates, a matrix with its rows first, and an enum as the number of its item.

    Raises:
        TypeError: The items have no such member that is a number.
    """
    held = rna_definition(owner).properties[collection]
    item = held.fixed_type if isinstance(held, bpy.types.CollectionProperty) else None
    prop = held if item is None else next((found for found in item.properties if type(found) in DTYPES), None) if member is None else item.properties[member]
    if prop is None or type(prop) not in DTYPES:
        raise TypeError(owner, collection, member)
    items, shape = getattr(owner, collection), Descriptor.dimensions(prop)
    values = numpy.empty((len(items), *shape), dtype=DTYPES[type(prop)])
    flat = values.reshape(-1)
    items.foreach_get(prop.identifier, flat.view(numpy.uint32) if isinstance(prop, bpy.types.IntProperty) and prop.subtype == "UNSIGNED" else flat)
    return (values.swapaxes(-1, -2) if len(shape) == 2 else values).astype(dtype or values.dtype, copy=False)


def is_definition(root: type[RnaOwner] | RnaOwner, /) -> TypeIs[type[RnaOwner]]:
    """Distinguishes a static RNA class from a live struct or collection."""
    return isinstance(root, type)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Descriptor", "member_values"]
