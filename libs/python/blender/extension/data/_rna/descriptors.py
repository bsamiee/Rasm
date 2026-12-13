"""RNA property definitions, their kinds, stored values, native writes, and write order."""

from base64 import b64encode
from collections.abc import Callable, Iterable, Mapping
from functools import partial
import inspect
from itertools import pairwise
import math
import operator
import os
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, Generic, TypeIs, TypeVar

import bpy
from expression import Error, NOTHING, Ok, Option, option, Result, Some, try_downcast
from expression.extra.result import catch
from idprop.types import IDPropertyGroup
import msgspec
import numpy
from numpy.typing import NDArray
from typing_extensions import TypeForm

from rasm.records import Fault, Outcome, Reason, typed

from .._ids.store import IdName
from .._lifecycle.reports import Refusal
from .paths import defined, definition_at, is_collection, Native, rna, rna_definition, RnaPath, root_in, Struct, struct_at, subclass

# --- [TYPES] ----------------------------------------------------------------------------

type Scalar = bool | int | float | str
type Value = Scalar | tuple[Scalar, ...] | IdName | None
_P_co = TypeVar("_P_co", bound=bpy.types.Property, covariant=True, default=bpy.types.Property)

# --- [CONSTANTS] ------------------------------------------------------------------------

LEADING = tuple(
    struct.bl_rna.properties[name]
    for struct, name in (
        (bpy.types.RenderSettings, "engine"),
        (bpy.types.ImageFormatSettings, "media_type"),
        (bpy.types.ImageFormatSettings, "file_format"),
        (bpy.types.ImageFormatSettings, "color_management"),
        (bpy.types.ColorManagedDisplaySettings, "display_device"),
        (bpy.types.ColorManagedViewSettings, "view_transform"),
        (bpy.types.UnitSettings, "system"),
        (bpy.types.DriverTarget, "id_type"),
    )
)
_GATED: Final[tuple[tuple[type, bpy.types.Property, bpy.types.Property, object], ...]] = tuple(
    (kind, properties[member], properties[governor], value)
    for kind, governor, value, members in (
        (bpy.types.ImageFormatSettings, "color_management", "OVERRIDE", ("linear_colorspace_settings", "view_settings", "display_settings")),
        (bpy.types.CompositorNodeImage, "has_layers", True, ("layer",)),
        (bpy.types.CompositorNodeImage, "has_views", True, ("view",)),
    )
    for properties in (kind.bl_rna.properties,)
    for member in members
)
_PATHS: Final = frozenset({"FILE_PATH", "DIR_PATH", "FILE_NAME"})
_SCRIPTS: Final = tuple(map(Path, bpy.utils.script_paths(use_user=False, user_pref=False, use_system_environment=False)))
DTYPES: Final[Mapping[type[bpy.types.Property], type[numpy.bool | numpy.int32 | numpy.float32]]] = MappingProxyType({
    bpy.types.BoolProperty: numpy.bool,
    bpy.types.IntProperty: numpy.int32,
    bpy.types.FloatProperty: numpy.float32,
    bpy.types.EnumProperty: numpy.int32,
})

# --- [MODELS] ---------------------------------------------------------------------------


class Descriptor(msgspec.Struct, Generic[_P_co], frozen=True, kw_only=True):  # ruff: ignore[non-pep695-generic-class]
    """Property definition from root type, no live data."""

    # --- [STATE]

    root: type[Native]
    owner: RnaPath = ()
    prop: _P_co
    coordinates: tuple[int, ...] = ()

    # --- [RESOLUTION]

    @property
    def path(self) -> RnaPath:
        """RNA path from root to property with element coordinates."""
        return (*self.owner, self.prop.identifier, *self.coordinates)

    @property
    def member(self) -> RnaPath:
        """RNA path from root to property, element coordinates left out, the data path an F-curve or driver names."""
        return (*self.owner, self.prop.identifier)

    @property
    def index(self) -> Option[int]:
        """Flat element index the host's `index=` keyword takes, Nothing for a whole member."""
        return Some(self.coordinates).filter(bool).map(lambda at: int(numpy.ravel_multi_index(at, self.dimensions(self.prop))))

    @staticmethod
    def split(path: RnaPath, /) -> Option[tuple[RnaPath, str, tuple[int, ...]]]:
        """Splits a member path at its last identifier into owner path, identifier, and trailing coordinates."""
        match next(((index, path[index]) for index in range(len(path) - 1, -1, -1) if not isinstance(path[index], int)), None):
            case index, str(identifier):
                return Some((path[:index], identifier, tuple(step for step in path[index + 1 :] if isinstance(step, int))))
            case _:
                return NOTHING

    @staticmethod
    def resolve[K: bpy.types.Property](root: type[Struct] | Native, path: RnaPath, kind: type[K]) -> Outcome["Descriptor[K]"]:
        """Resolves path to descriptor, outside fault for another kind.

        Args:
            root: Struct type whose definitions the path walks, or live struct whose refined definitions apply.
            path: RNA path from root to the member, element coordinates trailing.
            kind: Property class the member must hold.

        Returns:
            Descriptor, absent fault for a path naming no member or element.
        """
        stated = root if _is_definition(root) else type(root)

        def owned(owner: RnaPath) -> Option[bpy.types.Struct]:
            return definition_at(rna_definition(root), owner) if _is_definition(root) else struct_at(root, owner).bind(defined)

        def within(prop: bpy.types.Property, coordinates: tuple[int, ...]) -> bool:
            return not coordinates or (len(coordinates) == len(dimensions := Descriptor.dimensions(prop)) and all(0 <= coordinate < size for coordinate, size in zip(coordinates, dimensions)))

        return (
            Descriptor
            .split(path)
            .bind(lambda split: owned(split[0]).bind(lambda owner: option.of_optional(try_downcast(bpy.types.Property, owner.properties.get(split[1])))).map(lambda prop: (split, prop)))
            .filter(lambda found: within(found[1], found[0][2]))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, root, member=rna(path)))
            .bind(lambda found: typed(kind, rna(path), found[1]).map(lambda prop: Descriptor(root=stated, owner=found[0][0], prop=prop, coordinates=found[0][2])))
        )

    @staticmethod
    def of[K: bpy.types.Property](root: type[Struct], path: RnaPath, kind: type[K]) -> "Descriptor[K]":
        """Resolves a definition every host build declares, `LookupError` holding the fault text for a path naming no member of kind."""
        match Descriptor.resolve(root, path, kind):
            case Ok(found):
                return found
            case Error(faults):
                raise LookupError("\n".join(fault.message for fault in faults))

    @staticmethod
    def located(root: Native, path: RnaPath) -> "Outcome[tuple[Native, Descriptor]]":
        """Resolves path under a live root to the member's descriptor and holder, a collection holding members it declares (`RenderSlots.active`).

        Args:
            root: Live struct or collection the path starts from.
            path: RNA path from root to the member, element coordinates trailing.

        Returns:
            Holder and descriptor, absent fault for a path naming no member or a holder the host no longer reaches.
        """
        return Descriptor.resolve(root, path, bpy.types.Property).bind(
            lambda descriptor: struct_at(root, descriptor.owner).map(lambda holder: (holder, descriptor)).to_result_with(lambda: Fault.of(Reason.ABSENT, root, member=rna(descriptor.path)))
        )

    @staticmethod
    def saved(
        root: type[Struct] | Native, where: Callable[[bpy.types.Property], bool] = lambda _: True, *, owned: Callable[[str], bool] = lambda _: False, inactive: bool = False
    ) -> "tuple[Descriptor, ...]":
        """Returns host-declared members a saved file stores, without ID, name, hidden, and registered members and members a live struct's governor disables.

        Script properties assigned onto an existing class hold their definition as a class attribute, unlike host members and group annotations.
        These stay out unless bundled scripts define the pointed group (`Scene.cycles`) or `owned` names them, no read running another add-on's callbacks.
        Script pointers no write reached on a live struct stay out, a read creating storage the host saves.

        Args:
            root: Struct type, or live struct whose refined definition applies.
            where: Members kept beyond the saved rule.
            owned: Whether the reading extension declares a script property by its identifier, kept beside the host's own.
            inactive: Whether saved members disabled by their current governor remain included.

        Returns:
            Descriptors of root's own members in declaration order.
        """
        held, kind = rna_definition(root), root if _is_definition(root) else type(root)
        live = None if _is_definition(root) or is_collection(root) else root
        base = frozenset(bpy.types.ID.bl_rna.properties.values())

        def declared(prop: bpy.types.Property) -> bool:
            match getattr(kind, prop.identifier, None):
                case bpy.props._PropertyDeferred(keywords={"type": type() as group}):
                    return owned(prop.identifier) or catch(inspect.getfile, exception=TypeError)(group).map(lambda file: any(map(Path(file).is_relative_to, _SCRIPTS))).default_value(value=False)
                case bpy.props._PropertyDeferred():
                    return owned(prop.identifier)
                case _:
                    return True

        return tuple(
            Descriptor(root=kind, prop=prop)
            for prop in held.properties
            if not (prop.is_hidden or prop.is_skip_save or prop.is_deprecated or prop.is_registered or prop.is_registered_optional or prop == held.name_property or prop in base)
            and declared(prop)
            and not (live is not None and isinstance(prop, bpy.types.PointerProperty) and prop.is_runtime and not stored(live, prop.identifier))
            and (inactive or not any(isinstance(root, owner) and prop.identifier == member.identifier and getattr(root, governor.identifier) != value for owner, member, governor, value in _GATED))
            and where(prop)
        )

    def owner_of(self, context: Native, item: Option[Native] = NOTHING, *, inactive: bool = False) -> Option[Native]:
        """Returns live property owner from item, root, or context."""
        match item.filter(lambda value: isinstance(value, self.root)).default_value(context):
            case start if isinstance(start, self.root):
                found: Option[Native] = Some(start)
            case bpy.types.Context() as start:
                found = root_in(self.root, start)
            case _:
                found = NOTHING
        return found.bind(lambda value: struct_at(value, self.owner)).filter(
            lambda owner: defined(owner).filter(lambda held: try_downcast(bpy.types.Property, held.properties.get(self.prop.identifier)) == self.prop).is_some() and (inactive or effective(owner))
        )

    def leaves(self, compound: tuple[type[Struct], ...] = (), entered: frozenset[str] = frozenset()) -> "tuple[Descriptor, ...]":
        """Expands a setting into the leaf members a snapshot captures, `compound` pointers kept whole, a nested member kept when valued and structs in `entered` left out."""
        match self.prop:
            case bpy.types.PointerProperty(is_readonly=True, fixed_type=bpy.types.bpy_struct() as pointed) if not isinstance(pointed, (bpy.types.ID, *compound)):
                inside = entered | {pointed.identifier}
                return (
                    ()
                    if pointed.identifier in entered
                    else tuple(leaf for found in Descriptor.saved(type(pointed)) for leaf in Descriptor(root=self.root, owner=self.path, prop=found.prop).leaves(compound, inside))
                )
            case bpy.types.PointerProperty(fixed_type=fixed) if isinstance(fixed, compound):
                return (self,)
            case _:
                return (self,) if self.valued() or not entered else ()

    # --- [KINDS]

    @property
    def compound(self) -> bool:
        """Whether a native capture holds the member whole: a collection of structs other than IDs, or a curve mapping or profile pointer."""
        match self.prop:
            case bpy.types.CollectionProperty(fixed_type=fixed):
                return not isinstance(fixed, bpy.types.ID)
            case bpy.types.PointerProperty(fixed_type=fixed):
                return isinstance(fixed, bpy.types.CurveMapping | bpy.types.CurveProfile)
            case _:
                return False

    def valued(self, *, native: bool = False) -> bool:
        """Whether a capture holds the member as a value, a native capture adding compounds and writable pointers."""
        match self.prop:
            case bpy.types.CollectionProperty() | bpy.types.PointerProperty(is_readonly=True):
                return native and self.compound
            case bpy.types.PointerProperty():
                return native or isinstance(self.prop.fixed_type, bpy.types.ID)
            case _:
                return not self.prop.is_readonly

    # --- [BOUNDS]

    @property
    def meta(self) -> msgspec.Meta:
        """Record constraint of the member: hard range of a number."""
        match self.prop:
            case bpy.types.IntProperty() | bpy.types.FloatProperty() as number:
                return msgspec.Meta(ge=number.hard_min, le=number.hard_max)
            case _:
                return msgspec.Meta()

    # --- [VALUES]

    @staticmethod
    def dimensions(prop: bpy.types.Property) -> tuple[int, ...]:
        """Returns declared numeric array dimensions, empty for other properties."""
        match prop:
            case bpy.types.BoolProperty() | bpy.types.IntProperty() | bpy.types.FloatProperty() as array:
                return tuple(int(size) for size in numpy.asarray(array.array_dimensions) if size)
            case _:
                return ()

    def array(self, owner: Struct) -> bpy.types.bpy_prop_array:
        """Returns the owner's uncoerced array of a numeric array member, `TypeError` for any other member."""
        match owner.path_resolve(self.prop.identifier, False):  # ruff: ignore[boolean-positional-value-in-call]
            case bpy.types.bpy_prop_array() as held:
                return held
            case other:
                raise TypeError(other)

    def shape(self, owner: Struct) -> tuple[int, ...]:
        """Returns live array dimensions, outer length read from the owner's uncoerced array, a flat `MATRIX` array keeping its flat length."""
        return (operator.length_hint(self.array(owner)), *self.dimensions(rna_definition(owner).properties[self.prop.identifier])[1:])

    def read(self, owner: Native) -> Value:
        """Returns scalar, flat array, element, enum identifiers, `IdName`, struct identifier, or None."""
        name = self.prop.identifier
        struct = None if is_collection(owner) else owner
        match self.prop:
            case bpy.types.EnumProperty(is_enum_flag=True):
                return tuple(sorted(msgspec.convert(getattr(owner, name), frozenset[str])))
            case bpy.types.PointerProperty():
                return struct_at(owner, (name,)).map(lambda held: IdName.of(held) if isinstance(held, bpy.types.ID) else rna_definition(held).identifier).to_optional()
            case bpy.types.BoolProperty(is_array=True) | bpy.types.IntProperty(is_array=True) | bpy.types.FloatProperty(is_array=True) if struct is not None and self.coordinates:
                return _scalar(struct.path_resolve(rna((name, *self.coordinates))))
            case bpy.types.IntProperty(is_array=True) | bpy.types.FloatProperty(is_array=True) as prop if struct is not None:
                buffer: numpy.ndarray[tuple[int], numpy.dtype[numpy.bool | numpy.int32 | numpy.float32]] = numpy.empty(math.prod(self.shape(struct)), DTYPES[type(prop)])
                self.array(struct).foreach_get(buffer)
                return tuple[bool | int | float, ...](buffer.tolist())
            case bpy.types.BoolProperty(is_array=True):
                flags = numpy.asarray(getattr(owner, name), numpy.bool)
                return bool(flags[self.coordinates]) if self.coordinates else tuple(map(bool, flags.ravel()))
            case bpy.types.StringProperty(subtype="BYTE_STRING"):
                return msgspec.convert(msgspec.to_builtins(getattr(owner, name)), str)
            case _:
                return _scalar(getattr(owner, name))

    def live(self, owner: Native) -> Value | Struct:
        """Returns the member's value as `read` holds it, a pointer's struct itself in place of its `IdName` or identifier."""
        match struct_at(owner, (self.prop.identifier,)).to_optional() if isinstance(self.prop, bpy.types.PointerProperty) else self.read(owner):
            case bpy.types.bpy_prop_collection() as other:
                raise TypeError(other)
            case held:
                return held

    def equal(self, held: Value | Struct, desired: object) -> bool:
        """Compares floats by float32 bits, other values exactly."""
        match self.prop, desired:
            case bpy.types.StringProperty(subtype="BYTE_STRING"), bytes():
                return held == b64encode(desired).decode("ascii")
            case bpy.types.StringProperty(), bytes():
                return held == os.fsdecode(desired)
            case bpy.types.FloatProperty() as prop, _:
                return (
                    converted_value(desired, float | tuple[float, ...], prop)
                    .map(lambda number: numpy.array_equal(numpy.asarray(held, numpy.float32).view(numpy.uint32), numpy.asarray(number, numpy.float32).view(numpy.uint32)))
                    .default_value(value=False)
                )
            case _:
                return held == desired

    def write(self, owner: Native, value: Value | bytes | Struct) -> Outcome[Option[Value | Struct]]:
        """Assigns value through the host, returning prior value or Nothing when equal.

        Args:
            owner: Struct holding the member.
            value: Stored value, `IdName` of a pointed ID, or struct.

        Returns:
            Prior value, outside fault outside a range the host clamps, refused fault holding the host's error.
        """
        name = self.prop.identifier
        prior = self.live(owner)
        held = IdName.of(prior) if isinstance(prior, bpy.types.ID) and isinstance(value, IdName) else prior

        def published(_: object) -> Option[Value | Struct]:
            match self.prop.is_runtime, owner:
                case True, bpy.types.bpy_struct():
                    bpy.msgbus.publish_rna(key=owner.path_resolve(name, False))  # ty: ignore[invalid-argument-type]  # ruff: ignore[boolean-positional-value-in-call]
                case _:
                    pass
            return Some(prior)

        def stored() -> Outcome[object]:
            match self.prop, value:
                case bpy.types.FloatProperty() as real, _:
                    return converted_value(value, float | tuple[float, ...], real).bind(partial(self.quantized, real)).map(lambda held: held if held.ndim else float(held))
                case bpy.types.IntProperty() as integer, _:
                    bounded = Annotated[int, self.meta]
                    return converted_value(value, bounded | tuple[bounded, ...], integer)
                case bpy.types.StringProperty(subtype="BYTE_STRING") as text, str(encoded):
                    return converted_value(encoded, bytes, text).bind(partial(self.validated, text))
                case bpy.types.StringProperty() as text, str() | bytes() as content:
                    return self.validated(text, content)
                case _:
                    return Ok(value)

        def hosted(stored: object) -> Outcome[object]:
            match self.prop, stored:
                case bpy.types.EnumProperty(is_enum_flag=True), tuple(chosen):
                    return Ok(set(chosen))
                case bpy.types.PointerProperty(fixed_type=bpy.types.bpy_struct() as pointed), IdName() as identity:
                    return subclass(bpy.types.ID, pointed.identifier).bind(lambda kind: identity.resolve(kind).to_result_with(lambda: Fault.of(Reason.ABSENT, kind, member=identity.name)))
                case _:
                    return Ok(stored)

        def placed(native: object) -> Outcome[None]:
            @catch(exception=Exception)
            def write() -> None:
                match self.prop:
                    case bpy.types.BoolProperty(is_array=True) | bpy.types.IntProperty(is_array=True) | bpy.types.FloatProperty(is_array=True) as prop if not is_collection(owner):
                        values = numpy.array(self.array(owner), DTYPES[type(prop)])
                        values[self.coordinates] = numpy.asarray(native).reshape(values[self.coordinates].shape)
                        setattr(owner, name, values.tolist())
                    case _:
                        setattr(owner, name, native)

            match write():
                case Ok():
                    return Ok(None)
                case Error((AttributeError() | TypeError() | ValueError() | ReferenceError()) as error):
                    return Error(Fault.of(Refusal.REFUSED, rna(self.path), error))
                case Error(error):
                    raise error

        return Ok(NOTHING) if self.equal(held, value) else stored().bind(hosted).bind(placed).map(published)

    @staticmethod
    @numpy.errstate(over="ignore")
    def quantized(prop: bpy.types.FloatProperty, value: float | tuple[float, ...] | NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float32]]:
        """Returns float32 storage, outside fault outside hard range."""
        return Ok(numpy.asarray(value, dtype=numpy.float32)).filter_with(
            lambda target: not numpy.any((target < prop.hard_min) | (target > prop.hard_max)),
            lambda _: Fault.of(Reason.OUTSIDE, prop, value, member=f"values within hard range [{prop.hard_min}, {prop.hard_max}]"),
        )

    @staticmethod
    def validated[T: str | bytes](prop: bpy.types.StringProperty, value: T) -> Outcome[T]:
        """Returns storable value, outside fault for NUL or text past the host's length."""
        encoded = (os.fsencode(value) if prop.subtype in _PATHS else value.encode("utf-8")) if isinstance(value, str) else value
        text = Ok(value) if prop.subtype == "BYTE_STRING" else converted_value(os.fsdecode(value) if prop.subtype in _PATHS else value, Annotated[str, msgspec.Meta(pattern=r"^[^\x00]*$")], prop)
        return text.bind(lambda _: converted_value(encoded, Annotated[bytes, msgspec.Meta(max_length=prop.length_max - 1)], prop) if prop.length_max else Ok(encoded)).map(lambda _: value)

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
            case _, tuple() as values:
                return ", ".join(self.shown(item) for item in values)
            case _, None:
                return "none"
            case _:
                return str(value)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READS]


def custom_read(struct: Struct, name: str) -> Result[object, TypeError | ReferenceError]:
    """Returns an existing custom value or None, preserving native lookup failures."""

    def read() -> object:
        return struct.get(name)

    match catch(read, exception=Exception)():
        case Ok(value):
            return Ok(value)
        case Error((TypeError() | ReferenceError()) as error):
            return Error(error)
        case Error(error):
            raise error


def stored(struct: Struct, name: str) -> bool:
    """Whether a write left a value under a script pointer of struct.

    Host creates a script pointer's storage on first read, a drawn panel included, and empty groups and unset ID slots count as no write.

    Args:
        struct: Struct declaring the script pointer.
        name: Identifier of the script pointer.

    Returns:
        Whether the pointer's storage holds a written value.
    """

    def present(current: object, /) -> bool:
        match current:
            case bpy.types.PropertyGroup() | IDPropertyGroup():
                return any(map(present, current.values()))
            case None:
                return False
            case list() if not current:
                return False
            case _:
                return True

    return struct.is_property_set(name, ghost=False) and present(getattr(struct, name))


def effective(struct: Native) -> bool:
    """Whether host reads struct values, false under a gated member its governor disables."""
    return all(
        getattr(parent, governor.identifier) == value
        for parent, child in pairwise((*struct.rna_ancestors(), struct) if isinstance(struct, bpy.types.bpy_struct) else ())
        for owner, member, governor, value in _GATED
        if isinstance(parent, owner) and isinstance(member, bpy.types.PointerProperty) and getattr(parent, member.identifier) == child
    )


def differing[K: RnaPath | Descriptor](root: Native, members: Mapping[K, Value]) -> dict[K, Value]:
    """Returns members whose owner under root is absent or holds another value under `Descriptor.equal`.

    Args:
        root: Struct where descriptor owner paths and paths start.
        members: Value per member descriptor or path.

    Returns:
        Differing members under their given keys, an unresolved path among them.
    """
    return {
        key: value
        for key, value in members.items()
        if not any(
            descriptor.equal(descriptor.read(owner), value)
            for descriptor in ((key,) if isinstance(key, Descriptor) else Descriptor.resolve(root, key, bpy.types.Property).to_option().to_list())
            for owner in struct_at(root, descriptor.owner).to_list()
        )
    }


def _is_definition(root: type[Struct] | Native, /) -> TypeIs[type[Struct]]:
    """Distinguishes a static RNA class from a live struct or collection."""
    return isinstance(root, type)


def _scalar(value: object, /) -> Scalar:
    """Narrows a host member read to its scalar, any other value raising `TypeError` as a member the scalar arms of `Descriptor.read` never reach."""
    match value:
        case bool() | int() | float() | str() as scalar:
            return scalar
        case other:
            raise TypeError(other)


# --- [WRITES]


def assign(owner: object, name: str, value: object) -> Result[None, AttributeError | TypeError | ValueError | ReferenceError]:
    """Assigns a native member, preserving its lookup, value, and lifetime failures."""
    match catch(setattr, exception=Exception)(owner, name, value):
        case Ok():
            return Ok(None)
        case Error((AttributeError() | TypeError() | ValueError() | ReferenceError()) as error):
            return Error(error)
        case Error(error):
            raise error


def written(struct: Native, path: RnaPath, value: Value | bytes | Struct) -> Outcome[Option[Value | Struct]]:
    """Writes member at path through `Descriptor.write`."""
    return Descriptor.located(struct, path).bind(lambda found: found[1].write(found[0], value))


def sequenced[W](writes: Iterable[tuple[RnaPath, Native, Descriptor, W]]) -> tuple[tuple[RnaPath, Native, Descriptor, W], ...]:
    """Orders writes in host order.

    `LEADING` members go first, each resetting members it governs.
    Others group by owner path in holder class declaration order (socket `subtype` and `dimensions` before `default_value`).
    Elements follow their whole array.

    Args:
        writes: Owner path, holder struct, member descriptor, and value per write.

    Returns:
        Sorted writes.
    """
    return tuple(
        sorted(
            writes,
            key=lambda write: (
                LEADING.index(write[2].prop) if write[2].prop in LEADING else len(LEADING),
                write[0],
                rna_definition(write[1]).properties.find(write[2].prop.identifier),
                write[2].coordinates,
            ),
        )
    )


# --- [CONVERSIONS]


def converted_value[T](value: object, kind: TypeForm[T], subject: object) -> Outcome[T]:
    """Returns value converted to kind, outside fault naming the refused constraint."""

    @catch(exception=msgspec.ValidationError)
    def decoded() -> T:
        converted: T = msgspec.convert(value, kind)
        return converted

    return decoded().map_error(lambda error: Fault.of(Reason.OUTSIDE, subject, error, member=kind))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DTYPES", "LEADING", "Descriptor", "Scalar", "Value", "assign", "converted_value", "custom_read", "differing", "effective", "sequenced", "stored", "written"]
