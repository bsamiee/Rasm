"""RNA property definitions, their kinds, stored values, native writes, and host write ordering."""

from base64 import b64encode
from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import partial
import inspect
from itertools import pairwise
import math
from operator import length_hint
import os
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, Generic, overload, TypeIs, TypeVar

import bpy
from expression import Error, NOTHING, Ok, Option, option, Result, snd, Some, try_downcast
from expression.extra.result import catch
from idprop.types import IDPropertyGroup
import msgspec
import numpy
from numpy.typing import NDArray
from typing_extensions import TypeForm

from rasm.records.faults import Fault, Outcome, Reason, typed

from ...errors import HostReason
from ..ids.references import IdName
from .paths import defined, definition_at, is_collection, Native, rna, rna_definition, RnaPath, root_in, Step, Struct, struct_at, subclass, target_type

# --- [TYPES] ----------------------------------------------------------------------------

type Scalar = bool | int | float | str
type Value = Scalar | tuple[Scalar, ...] | IdName | None
type MessageKey = bpy.types.Property | bpy.types.Struct | type[Struct] | tuple[bpy.types.Struct | type[Struct], str]
P_co = TypeVar("P_co", bound=bpy.types.Property, covariant=True, default=bpy.types.Property)

# --- [CONSTANTS] ------------------------------------------------------------------------

LEADING: Final[Mapping[bpy.types.Property, int]] = MappingProxyType({
    struct.bl_rna.properties[name]: rank
    for rank, (struct, name) in enumerate((
        (bpy.types.RenderSettings, "engine"),
        (bpy.types.ImageFormatSettings, "media_type"),
        (bpy.types.ImageFormatSettings, "file_format"),
        (bpy.types.ImageFormatSettings, "color_management"),
        (bpy.types.ColorManagedInputColorspaceSettings, "interop_id"),
        (bpy.types.ColorManagedSequencerColorspaceSettings, "interop_id"),
        (bpy.types.ColorManagedDisplaySettings, "display_device"),
        (bpy.types.ColorManagedViewSettings, "view_transform"),
        (bpy.types.UnitSettings, "system"),
        (bpy.types.DriverTarget, "id_type"),
    ))
})
GATED: Final[tuple[tuple[type, bpy.types.Property, bpy.types.Property, object], ...]] = tuple(
    (kind, properties[member], properties[governor], value)
    for kind, governor, value, members in (
        (bpy.types.ImageFormatSettings, "color_management", "OVERRIDE", ("linear_colorspace_settings", "view_settings", "display_settings")),
        (bpy.types.ImageFormatSettings, "has_linear_colorspace", True, ("linear_colorspace_settings",)),
        (bpy.types.CompositorNodeImage, "has_layers", True, ("layer",)),
        (bpy.types.CompositorNodeImage, "has_views", True, ("view",)),
    )
    for properties in (kind.bl_rna.properties,)
    for member in members
)
PATHS: Final = frozenset({"FILE_PATH", "DIR_PATH", "FILE_NAME"})
SCRIPTS: Final = tuple(map(Path, bpy.utils.script_paths(use_user=False, user_pref=False, use_system_environment=False)))
DTYPES: Final[Mapping[type[bpy.types.Property], type[numpy.bool | numpy.int32 | numpy.float32]]] = MappingProxyType({
    bpy.types.BoolProperty: numpy.bool,
    bpy.types.IntProperty: numpy.int32,
    bpy.types.FloatProperty: numpy.float32,
    bpy.types.EnumProperty: numpy.int32,
})

# --- [MODELS] ---------------------------------------------------------------------------


class Descriptor(msgspec.Struct, Generic[P_co], frozen=True, kw_only=True):  # ruff: ignore[non-pep695-generic-class]
    """Property definition from root type, no live data."""

    # --- [STATE]

    root: type[Native]
    owner: RnaPath = ()
    prop: P_co
    coordinates: tuple[int, ...] = ()

    # --- [RESOLUTION]

    @property
    def path(self) -> RnaPath:
        """RNA path from root to property with element coordinates."""
        return (*self.member, *self.coordinates)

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
        index = next((index for index in reversed(range(len(path))) if not isinstance(path[index], int)), -1)
        return Some((path[:index], identifier, tuple(step for step in path[index + 1 :] if isinstance(step, int)))) if index >= 0 and isinstance(identifier := path[index], str) else NOTHING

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
        if not is_definition(root):
            return Descriptor.located(root, path, kind).map(snd)
        match next(((definition, parts) for parts in Descriptor.split(path).to_list() for definition in definition_at(rna_definition(root), parts[0]).to_list()), None):
            case definition, parts:
                return Descriptor._member(root, definition, parts, kind)
            case _:
                return Error(Fault.of(Reason.ABSENT, root, member=rna(path)))

    @staticmethod
    def of[K: bpy.types.Property](root: type[Struct], path: RnaPath, kind: type[K]) -> "Descriptor[K]":
        """Resolves a definition every host build declares, raising `LookupError` holding the fault text when missing."""
        match Descriptor.resolve(root, path, kind):
            case Ok(found):
                return found
            case Error(faults):
                raise LookupError("\n".join(fault.message for fault in faults))

    @staticmethod
    @overload
    def located(root: Native, path: RnaPath) -> "Outcome[tuple[Native, Descriptor]]": ...
    @staticmethod
    @overload
    def located[K: bpy.types.Property](root: Native, path: RnaPath, kind: type[K]) -> "Outcome[tuple[Native, Descriptor[K]]]": ...
    @staticmethod
    def located(root: Native, path: RnaPath, kind: type[bpy.types.Property] = bpy.types.Property) -> "Outcome[tuple[Native, Descriptor]]":
        """Resolves path under a live root to the member's descriptor and holder, a collection holding members it declares (`RenderSlots.active`).

        Args:
            root: Live struct or collection the path starts from.
            path: RNA path from root to the member, element coordinates trailing.
            kind: Property class the member must hold.

        Returns:
            Holder and descriptor, absent fault for a path naming no member or a holder the host no longer reaches.
        """
        found = ((holder, definition, parts) for parts in Descriptor.split(path).to_list() for holder in struct_at(root, parts[0]).to_list() for definition in defined(holder).to_list())
        match next(found, None):
            case holder, definition, parts:
                return Descriptor._member(type(root), definition, parts, kind).map(lambda descriptor: (holder, descriptor))
            case _:
                return Error(Fault.of(Reason.ABSENT, root, member=rna(path)))

    @staticmethod
    def _member[K: bpy.types.Property](root: type[Native], definition: bpy.types.Struct, parts: tuple[RnaPath, str, tuple[int, ...]], kind: type[K], /) -> "Outcome[Descriptor[K]]":
        owner, name, coordinates = parts

        def within(prop: bpy.types.Property) -> bool:
            return not coordinates or (len(coordinates) == len(dimensions := Descriptor.dimensions(prop)) and all(0 <= coordinate < size for coordinate, size in zip(coordinates, dimensions)))

        path = rna((*owner, name, *coordinates))
        return (
            option
            .of_optional(try_downcast(bpy.types.Property, definition.properties.get(name)))
            .filter(within)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, root, member=path))
            .bind(lambda prop: typed(kind, path, prop).map(lambda member: Descriptor(root=root, owner=owner, prop=member, coordinates=coordinates)))
        )

    @staticmethod
    def saved(
        root: type[Struct] | Native, where: Callable[[bpy.types.Property], bool] = lambda _: True, *, owned: Callable[[str], bool] = lambda _: False, inactive: bool = False
    ) -> "tuple[Descriptor, ...]":
        """Returns host-declared members a saved file stores, excluding ID/name/hidden/registered members and governor-disabled members.

        Args:
            root: Struct type, or live struct whose refined definition applies.
            where: Members kept beyond the saved rule.
            owned: Whether the reading extension declares a script property by its identifier, kept beside the host's own.
            inactive: Whether saved members disabled by their current governor remain included.

        Returns:
            Descriptors of root's own members in declaration order.
        """
        held, kind = rna_definition(root), root if is_definition(root) else type(root)
        live = None if is_definition(root) or is_collection(root) else root
        base = frozenset(bpy.types.ID.bl_rna.properties.values())
        disabled = frozenset(prop.identifier for prop in _disabled(live)) if live is not None and not inactive else frozenset()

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
            if not (prop.is_hidden or prop.is_skip_save or prop.is_deprecated or prop.is_registered or prop.is_registered_optional or prop == held.name_property or prop in base)
            and declared(prop)
            and not (live is not None and isinstance(prop, bpy.types.PointerProperty) and prop.is_runtime and not stored(live, prop.identifier))
            and prop.identifier not in disabled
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

    # --- [KINDS]

    @property
    def compound(self) -> bool:
        """Whether a native capture holds the member whole: a collection of non-ID structs, or a curve mapping or profile pointer."""
        match self.prop:
            case bpy.types.CollectionProperty() as prop:
                kind = target_type(prop)
                return kind is None or not issubclass(kind, bpy.types.ID)
            case bpy.types.PointerProperty() as prop:
                kind = target_type(prop)
                return kind is not None and issubclass(kind, bpy.types.CurveMapping | bpy.types.CurveProfile)
            case _:
                return False

    def valued(self, *, native: bool = False) -> bool:
        """Whether a capture holds the member as a value, a native capture adding compounds and writable pointers."""
        match self.prop:
            case bpy.types.CollectionProperty() | bpy.types.PointerProperty(is_readonly=True):
                return native and self.compound
            case bpy.types.PointerProperty() as prop:
                return native or ((kind := target_type(prop)) is not None and issubclass(kind, bpy.types.ID))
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
                return tuple(filter(None, array.array_dimensions))
            case _:
                return ()

    def array(self, owner: Struct) -> bpy.types.bpy_prop_array:
        """Returns the owner's uncoerced array of a numeric array member, raising `TypeError` for any other member."""
        match owner.path_resolve(self.prop.identifier, False):  # ruff: ignore[boolean-positional-value-in-call]
            case bpy.types.bpy_prop_array() as held:
                return held
            case other:
                raise TypeError(other)

    def shape(self, owner: Struct) -> tuple[int, ...]:
        """Returns live array dimensions, outer length read from the owner's uncoerced array."""
        return self._shape(owner, self.array(owner))

    def _shape(self, owner: Struct, array: bpy.types.bpy_prop_array) -> tuple[int, ...]:
        return (length_hint(array), *self.dimensions(rna_definition(owner).properties[self.prop.identifier])[1:])

    def read(self, owner: Native) -> Value:
        """Returns scalar, flat array, element, enum identifiers, `IdName`, struct identifier, or None."""
        match self.live(owner):
            case bpy.types.ID() as block:
                return IdName.of(block)
            case bpy.types.bpy_struct() as pointed:
                return rna_definition(pointed).identifier
            case value:
                return value

    def live(self, owner: Native) -> Value | Struct:
        """Returns the member's value as `read` holds it, a pointer's struct itself in place of its `IdName` or identifier."""
        name = self.prop.identifier
        struct = None if is_collection(owner) else owner
        match self.prop:
            case bpy.types.EnumProperty(is_enum_flag=True):
                return tuple(sorted(msgspec.convert(getattr(owner, name), frozenset[str])))
            case bpy.types.PointerProperty():
                match struct_at(owner, (name,)).to_optional():
                    case bpy.types.bpy_prop_collection() as other:
                        raise TypeError(other)
                    case held:
                        return held
            case bpy.types.BoolProperty(is_array=True) | bpy.types.IntProperty(is_array=True) | bpy.types.FloatProperty(is_array=True) if struct is not None and self.coordinates:
                return scalar_value(struct.path_resolve(rna((name, *self.coordinates))))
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
        prior = self.live(owner)
        held = IdName.of(prior) if isinstance(prior, bpy.types.ID) and isinstance(value, IdName) else prior
        if self.equal(held, value):
            return Ok(NOTHING)

        name = self.prop.identifier
        refused = partial(Fault.of, HostReason.REFUSED, f"{type(owner).__name__}.{rna(self.path)}")

        def prepared() -> Outcome[object]:
            match self.prop, value:
                case bpy.types.FloatProperty() as real, _:
                    limits = self.float_bounds(owner, real)
                    return converted_value(value, float | tuple[float, ...], real).bind(partial(self.quantized, real, limits=limits)).map(lambda target: target if target.ndim else float(target))
                case bpy.types.IntProperty() as integer, _:
                    bounded = Annotated[int, self.meta]
                    return converted_value(value, bounded | tuple[bounded, ...], integer)
                case bpy.types.StringProperty(subtype="BYTE_STRING") as text, str(encoded):
                    return converted_value(encoded, bytes, text).bind(partial(self.validated, text))
                case bpy.types.StringProperty() as text, str() | bytes() as content:
                    return self.validated(text, content)
                case bpy.types.EnumProperty(is_enum_flag=True), tuple(chosen):
                    return Ok(set(chosen))
                case bpy.types.PointerProperty(fixed_type=bpy.types.bpy_struct() as pointed), IdName() as identity:
                    return subclass(bpy.types.ID, pointed.identifier).bind(lambda kind: identity.resolve(kind).to_result_with(lambda: Fault.of(Reason.ABSENT, kind, member=identity.name)))
                case _:
                    return Ok(value)

        def placed(native: object) -> Outcome[None]:
            try:
                match self.prop:
                    case bpy.types.BoolProperty(is_array=True) | bpy.types.IntProperty(is_array=True) | bpy.types.FloatProperty(is_array=True) as prop if not is_collection(owner):
                        array = self.array(owner)
                        shape = self._shape(owner, array)
                        values = numpy.asarray(native, dtype=DTYPES[type(prop)]).reshape(shape[len(self.coordinates) :])
                        if self.coordinates:
                            current = numpy.array(array, DTYPES[type(prop)])
                            current[self.coordinates] = values
                            values = current
                        native = values.tolist()
            except (AttributeError, TypeError, ValueError, ReferenceError) as error:
                return Error(refused(error))
            return assign(owner, name, native).map_error(refused)

        return prepared().bind(placed).map(lambda _: Some(prior))

    @staticmethod
    def float_bounds(owner: Native, prop: bpy.types.FloatProperty, /) -> tuple[float, float]:
        """Resolve live socket limits before using the static RNA range.

        A standard scalar socket can store a full float even when its factor
        slider spans zero to one. Group interfaces carry their own bounds.

        Returns:
            The minimum and maximum values available for this member.
        """
        match owner, prop.identifier:
            case bpy.types.NodeSocketStandard(type="VALUE"), "default_value":
                full = float(numpy.finfo(numpy.float32).max)
                return (0.0 if prop.subtype == "UNSIGNED" else -full, full)
            case bpy.types.NodeTreeInterfaceSocket(), "default_value":
                return getattr(owner, "min_value", prop.hard_min), getattr(owner, "max_value", prop.hard_max)
            case _:
                return prop.hard_min, prop.hard_max

    @staticmethod
    @numpy.errstate(over="ignore")
    def quantized(prop: bpy.types.FloatProperty, value: float | tuple[float, ...] | NDArray[numpy.float64], *, limits: tuple[float, float] | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Returns float32 storage, with a fault outside the supplied or declared bounds."""
        low, high = (prop.hard_min, prop.hard_max) if limits is None else limits
        return Ok(numpy.asarray(value, dtype=numpy.float32)).filter_with(
            lambda target: not numpy.any((target < low) | (target > high)), lambda _: Fault.of(Reason.OUTSIDE, prop, value, member=f"values within hard range [{low}, {high}]")
        )

    @staticmethod
    def validated[T: str | bytes](prop: bpy.types.StringProperty, value: T) -> Outcome[T]:
        """Returns storable value, outside fault for NUL or text past the host's length."""
        path = prop.subtype in PATHS
        encoded = (os.fsencode(value) if path else value.encode()) if isinstance(value, str) else value
        text = Ok(value) if prop.subtype == "BYTE_STRING" else converted_value(os.fsdecode(value) if path else value, Annotated[str, msgspec.Meta(pattern=r"^[^\x00]*$")], prop)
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
            case _, tuple(values):
                return ", ".join(self.shown(item) for item in values)
            case _, None:
                return "none"
            case _:
                return str(value)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READS]


def custom_read(struct: Struct, name: str) -> Result[object, TypeError | ReferenceError]:
    """Returns an existing custom value or None, preserving native lookup failures."""
    try:
        return Ok(struct.get(name))
    except (TypeError, ReferenceError) as error:
        return Error(error)


def stored(struct: Struct, name: str) -> bool:
    """Whether a write left a value under a script pointer of struct.

    Host creates a script pointer's storage on first read, and empty groups and unset ID slots count as no write.

    Args:
        struct: Struct declaring the script pointer.
        name: Identifier of the script pointer.

    Returns:
        Whether the pointer's storage holds a written value.
    """

    def present(current: object, /) -> bool:
        match current:
            case bpy.types.PropertyGroup() as group:
                return any(map(present, group.values())) or any(stored(group, prop.identifier) for prop in rna_definition(group).properties if prop.is_runtime)
            case IDPropertyGroup():
                return any(map(present, current.values()))
            case list() | bpy.types.bpy_prop_collection():
                return bool(current)
            case None:
                return False
            case _:
                return True

    return struct.is_property_set(name, ghost=False) and present(getattr(struct, name))


def _disabled(struct: Struct, /) -> Iterator[bpy.types.Property]:
    return (member for owner, member, governor, value in GATED if isinstance(struct, owner) and getattr(struct, governor.identifier) != value)


def effective(struct: Native) -> bool:
    """Whether host reads struct values, false under a gated member its governor disables."""
    return not any(
        getattr(parent, member.identifier) == child
        for parent, child in pairwise((*struct.rna_ancestors(), struct) if not is_collection(struct) else ())
        for member in _disabled(parent)
        if isinstance(member, bpy.types.PointerProperty)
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
            for owner, descriptor in (((holder, key) for holder in struct_at(root, key.owner).to_list()) if isinstance(key, Descriptor) else Descriptor.located(root, key).to_option().to_list())
        )
    }


def is_definition(root: type[Struct] | Native, /) -> TypeIs[type[Struct]]:
    """Distinguishes a static RNA class from a live struct or collection."""
    return isinstance(root, type)


def scalar_value(value: object, /) -> Scalar:
    """Narrows a host member read to its scalar, raising `TypeError` for non-scalar host values."""
    match value:
        case bool() | int() | float() | str() as scalar:
            return scalar
        case other:
            raise TypeError(other)


# --- [WRITES]


def publish_rna(key: MessageKey | Descriptor, /) -> None:
    """Publishes a RNA message-bus notification for a descriptor or typed RNA key."""
    target: bpy.types.Property | bpy.types.Struct | tuple[bpy.types.Struct, str]
    match key:
        case Descriptor():
            owner = definition_at(rna_definition(key.root), key.owner).default_with(lambda: rna_definition(key.root))
            target = (owner, key.prop.identifier)
        case owner, str(name):
            target = (owner if isinstance(owner, bpy.types.Struct) else rna_definition(owner), name)
        case type() as struct_type:
            target = rna_definition(struct_type)
        case bpy.types.Property() | bpy.types.Struct() as struct_or_prop:
            target = struct_or_prop
    bpy.msgbus.publish_rna(key=target)


def assign(owner: object, name: str, value: object) -> Result[None, AttributeError | TypeError | ValueError | ReferenceError]:
    """Assigns a native member, preserving its lookup, value, and lifetime failures."""
    try:
        setattr(owner, name, value)
    except (AttributeError, TypeError, ValueError, ReferenceError) as error:
        return Error(error)
    return Ok(None)


def written(struct: Native, path: RnaPath, value: Value | bytes | Struct) -> Outcome[Option[Value | Struct]]:
    """Writes member at path through `Descriptor.write`."""
    return Descriptor.located(struct, path).bind(lambda found: found[1].write(found[0], value))


def sequenced[W](writes: Iterable[tuple[RnaPath, Native, Descriptor, W]]) -> tuple[tuple[RnaPath, Native, Descriptor, W], ...]:
    """Orders writes in host order: `LEADING` members first, then by owner path, declaration index, and array coordinates.

    Args:
        writes: Owner path, holder struct, member descriptor, and value per write.

    Returns:
        Sorted writes.
    """

    def order(write: tuple[RnaPath, Native, Descriptor, W]) -> tuple[int, tuple[tuple[int, Step], ...], int, tuple[int, ...]]:
        path, owner, descriptor, _ = write
        steps = tuple((0 if isinstance(step, str) else 1 if isinstance(step, int) else 2, step) for step in path)
        return LEADING.get(descriptor.prop, len(LEADING)), steps, rna_definition(owner).properties.find(descriptor.prop.identifier), descriptor.coordinates

    return tuple(sorted(writes, key=order))


# --- [CONVERSIONS]


def converted_value[T](value: object, kind: TypeForm[T], subject: object) -> Outcome[T]:
    """Returns value converted to kind, outside fault naming the refused constraint."""

    @catch(exception=msgspec.ValidationError)
    def decoded() -> T:
        converted: T = msgspec.convert(value, kind)
        return converted

    return decoded().map_error(lambda error: Fault.of(Reason.OUTSIDE, subject, error, member=kind))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DTYPES",
    "GATED",
    "LEADING",
    "Descriptor",
    "MessageKey",
    "Scalar",
    "Value",
    "assign",
    "converted_value",
    "custom_read",
    "differing",
    "effective",
    "publish_rna",
    "sequenced",
    "stored",
    "written",
]
