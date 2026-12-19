"""Declarative node-tree sockets, panels, and conversion between records and interfaces."""

from collections.abc import Callable, Iterator, Mapping
from enum import Enum
from functools import partial
import inspect
from itertools import chain, starmap
from types import MemberDescriptorType
from typing import Final, Literal, Protocol, runtime_checkable, Self, TypeGuard

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec.structs
import numpy
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import words

from ..data.lifecycle.identity import Key
from ..data.rna.descriptors import Value
from ..data.rna.paths import RnaPath
from .content import Content
from .items import MenuItem, MenuItems
from .sockets import base_socket, DefaultInput, StructureType
from .stock import resolve_stocks, StockInput, StockSpec, template_kind

# --- [TYPES] --------------------------------------------------------------------------------

type DesiredItem = tuple[Socket, Literal["INPUT", "OUTPUT"]] | InterfacePanel

# --- [CONSTANTS] ----------------------------------------------------------------------------

SINGLE_MAX: Final = float(numpy.finfo(numpy.float32).max)

# --- [MODELS] -------------------------------------------------------------------------------


@runtime_checkable
class Socketed(Protocol):
    """Record stating the group sockets its fields take (a stock node's settings) in place of the sockets its field types give."""

    @property
    def sockets(self) -> "tuple[Socket, ...]":
        """Group sockets keyed by field name."""
        ...


class Socket(msgspec.Struct, frozen=True, kw_only=True):
    """Interface socket with a native type or stock input and optional overrides."""

    key: Key
    kind: type[bpy.types.NodeSocket] | StockInput
    name: str | None = None
    description: str = ""
    min_value: float | None = None
    max_value: float | None = None
    default_value: Value = None
    default_input: DefaultInput | None = None
    structure_type: StructureType | None = None
    hide_value: bool | None = None
    hide_in_modifier: bool | None = None
    always_expanded: bool | None = None
    optional_label: bool | None = None
    is_panel_toggle: bool | None = None
    menu_expanded: bool | None = None
    is_inspect_output: bool | None = None
    attribute_domain: str | None = None
    default_attribute_name: str | None = None
    items: tuple[MenuItem, ...] = ()

    @property
    def title(self) -> str:
        """Stated name, else the key's display name."""
        return bpy.path.display_name(self.key) if self.name is None else self.name

    @property
    def stock(self) -> Option[StockInput]:
        """Stock node input the socket takes its declaration from, Nothing for a stated class."""
        return option.of_optional(try_downcast(StockInput, self.kind))

    @property
    def refined(self) -> type[bpy.types.NodeSocket]:
        """Concrete socket class or static template type before resolution."""
        return template_kind(self.kind) if isinstance(self.kind, StockInput) else self.kind

    def resolved(self, specs: Mapping[StockInput, StockSpec], /) -> "Socket":
        """Applies native defaults to the socket while preserving explicit overrides."""
        match specs.get(self.kind) if isinstance(self.kind, StockInput) else None:
            case StockSpec() as spec:
                return msgspec.structs.replace(
                    self,
                    kind=spec.kind,
                    description=self.description or spec.description,
                    min_value=spec.min_value if self.min_value is None else self.min_value,
                    max_value=spec.max_value if self.max_value is None else self.max_value,
                    default_value=spec.default_value if self.default_value is None else self.default_value,
                )
            case None:
                return self

    @property
    def base(self) -> type[bpy.types.NodeSocket]:
        """Base socket class an interface item takes as its socket type."""
        return base_socket(self.refined)

    @property
    def members(self) -> dict[RnaPath, Value]:
        """Interface members by path in write order: subtype, dimensions, finite bounds, default, and Blender 5.4 socket attributes."""
        kind = self.refined
        base = base_socket(kind)
        properties = kind.bl_rna.properties
        limited = self.min_value is not None or self.max_value is not None
        match properties["default_value"] if (kind is not base or limited) and "default_value" in properties else None:
            case bpy.types.FloatProperty() | bpy.types.IntProperty() as prop:
                bounded = limited or abs(prop.hard_max) < SINGLE_MAX
                subtype = None if kind is base or prop.subtype == "NONE" else prop.subtype
                dimensions = prop.array_length if kind is not base and prop.is_array else None
                low, high = (prop.hard_min, prop.hard_max) if bounded else (None, None)
            case bpy.types.StringProperty(subtype=value):
                subtype, dimensions, low, high = None if value == "NONE" else value, None, None, None
            case _:
                subtype, dimensions, low, high = None, None, None, None
        hide_value = True if self.hide_value is None and self.default_input is not None and self.default_input != "VALUE" else self.hide_value
        return {
            path: value
            for path, value in (
                (("subtype",), subtype),
                (("dimensions",), dimensions),
                (("min_value",), low if self.min_value is None else self.min_value),
                (("max_value",), high if self.max_value is None else self.max_value),
                (("default_value",), self.default_value),
                (("hide_value",), hide_value),
                (("default_input",), self.default_input),
                (("structure_type",), self.structure_type),
                (("hide_in_modifier",), self.hide_in_modifier),
                (("always_expanded",), self.always_expanded),
                (("optional_label",), self.optional_label),
                (("is_panel_toggle",), self.is_panel_toggle),
                (("menu_expanded",), self.menu_expanded),
                (("is_inspect_output",), self.is_inspect_output),
                (("attribute_domain",), self.attribute_domain),
                (("default_attribute_name",), self.default_attribute_name),
            )
            if value is not None
        }

    @classmethod
    def of(cls, key: Key, annotation: object, default: Value | Enum = None, /) -> Option[Self]:
        """Builds the socket a typed value declares, bounds and description from its `msgspec.Meta`, its class from a socket class or `StockInput` its `Annotated` metadata holds."""

        def bound(inclusive: float | None, exclusive: float | None) -> float | None:
            held = exclusive if inclusive is None else inclusive
            return held if held is None or abs(held) < SINGLE_MAX else None

        value: Value = MenuItem.of(default).name if isinstance(default, Enum) else default
        match msgspec.inspect.type_info(annotation):
            case msgspec.inspect.Metadata(type=info, extra_json_schema={"description": str(stated)}):
                described = stated
            case msgspec.inspect.Metadata(type=info) | info:
                described = ""
        metadata = inspect_annotation(annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="eager").metadata
        low, high = None, None
        items: tuple[MenuItem, ...] = ()
        match next((held for held in metadata if isinstance(held, StockInput) or (isinstance(held, type) and issubclass(held, bpy.types.NodeSocket))), None), info:
            case (StockInput() | type()) as kind, msgspec.inspect.FloatType(ge=ge, gt=gt, le=le, lt=lt) | msgspec.inspect.IntType(ge=ge, gt=gt, le=le, lt=lt):
                low, high = bound(ge, gt), bound(le, lt)
            case (StockInput() | type()) as kind, _:
                pass
            case None, msgspec.inspect.BoolType():
                kind = bpy.types.NodeSocketBool
            case None, msgspec.inspect.IntType(ge=ge, gt=gt, le=le, lt=lt):
                kind, low, high = bpy.types.NodeSocketInt, bound(ge, gt), bound(le, lt)
            case None, msgspec.inspect.FloatType(ge=0.0, le=1.0):
                kind = bpy.types.NodeSocketFloatFactor
            case None, msgspec.inspect.FloatType(ge=ge, gt=gt, le=le, lt=lt):
                kind, low, high = bpy.types.NodeSocketFloat, bound(ge, gt), bound(le, lt)
            case None, msgspec.inspect.StrType():
                kind = bpy.types.NodeSocketString
            case None, msgspec.inspect.TupleType(item_types=(msgspec.inspect.FloatType(), msgspec.inspect.FloatType())):
                kind = bpy.types.NodeSocketVector2D
            case None, msgspec.inspect.TupleType(item_types=(msgspec.inspect.FloatType(), msgspec.inspect.FloatType(), msgspec.inspect.FloatType())):
                kind = bpy.types.NodeSocketVector
            case None, msgspec.inspect.TupleType(item_types=(msgspec.inspect.FloatType(), msgspec.inspect.FloatType(), msgspec.inspect.FloatType(), msgspec.inspect.FloatType())):
                kind = bpy.types.NodeSocketVector4D
            case None, msgspec.inspect.TupleType(item_types=(msgspec.inspect.IntType(), msgspec.inspect.IntType())):
                kind = bpy.types.NodeSocketIntVector2D
            case None, msgspec.inspect.TupleType(item_types=(msgspec.inspect.IntType(), msgspec.inspect.IntType(), msgspec.inspect.IntType())):
                kind = bpy.types.NodeSocketIntVector3D
            case None, msgspec.inspect.EnumType(cls=enum):
                kind, items = bpy.types.NodeSocketMenu, MenuItems.of(enum).items
            case None, msgspec.inspect.LiteralType(values=values) if all(isinstance(held, str) for held in values):
                kind, items = bpy.types.NodeSocketMenu, tuple(MenuItem(name=str(held)) for held in values)
            case _:
                return NOTHING
        return Some(cls(key=key, kind=kind, description=described, default_value=value, min_value=low, max_value=high, items=items))


class Interface(msgspec.Struct, frozen=True, kw_only=True):
    """Group interface items in Blender order."""

    outputs: tuple[Socket, ...] = ()
    inputs: tuple[Socket, ...] = ()
    panels: tuple["InterfacePanel", ...] = ()

    @property
    def menu(self) -> MenuItems:
        """Menu items selecting one of the interface's panels, each under the panel's title and description."""
        return MenuItems(items=tuple(panel.item for panel in self.panels))

    def walked(self, parent: Option[Key] = NOTHING) -> Iterator[tuple[Key, DesiredItem, Option[Key], int]]:
        """Walks interface items in preorder, yielding key, item, parent key, and position after any panel toggle."""

        def rows(item: DesiredItem, position: int, /) -> Iterator[tuple[Key, DesiredItem, Option[Key], int]]:
            match item:
                case InterfacePanel(key=key):
                    yield key, item, parent, position
                    yield from item.walked(Some(key))
                case socket, _:
                    yield socket.key, item, parent, position

        items: tuple[DesiredItem, ...] = (*((socket, "OUTPUT") for socket in self.outputs), *((socket, "INPUT") for socket in self.inputs), *self.panels)
        first = int(self.toggle.is_some()) if isinstance(self, InterfacePanel) else 0
        yield from (row for position, item in enumerate(items, first) for row in rows(item, position))

    def stocks(self) -> tuple[StockInput, ...]:
        """Collects every distinct `StockInput` declared at any depth in this interface."""
        return tuple(dict.fromkeys(stock for _, entry, _, _ in self.walked() if not isinstance(entry, InterfacePanel) for stock in entry[0].stock.to_list()))

    def resolved(self, *, stocks: dict[StockInput, StockSpec] | None = None) -> Outcome[Self]:
        """Resolves stock inputs at the host boundary with native defaults and bounds."""
        match self.stocks():
            case ():
                return Ok(self)
            case pending:
                return resolve_stocks(pending, stocks=stocks).map(lambda specs: mapped_interface(self, lambda socket: socket.resolved(specs), lambda panel: panel))

    def defaulted(self, values: Mapping[Key, Value], /) -> Self:
        """Returns the interface with the default of each socket at any depth `values` keys replaced."""
        return mapped_interface(self, lambda held: msgspec.structs.replace(held, default_value=values[held.key]) if held.key in values else held, lambda held: held)


class InterfacePanel(Interface, frozen=True, kw_only=True):
    """Interface panel with optional toggle, titled by its key unless named."""

    key: Key
    name: str | None = None
    description: str = ""
    closed: bool = False
    toggle: Option[bool] = NOTHING

    @property
    def title(self) -> str:
        """Stated name, else the key's display name."""
        return bpy.path.display_name(self.key) if self.name is None else self.name

    @property
    def item(self) -> MenuItem:
        """Menu item selecting the panel, under its title and description."""
        return MenuItem(name=self.title, description=self.description)

    def socket(self, *path: object) -> Socket:
        """Returns the socket at a key path under the panel, raising `LookupError` when absent."""
        match found_item(self, item_key(self.key, *path)):
            case Some((Socket() as found, _)):
                return found
            case _:
                raise LookupError(f"{item_key(self.key, *path)} names no socket under {self.key}")

    def panel(self, *path: object) -> "InterfacePanel":
        """Returns the panel at a key path under the panel, raising `LookupError` when absent."""
        match found_item(self, item_key(self.key, *path)):
            case Some(InterfacePanel() as found):
                return found
            case _:
                raise LookupError(f"{item_key(self.key, *path)} names no panel under {self.key}")

    @classmethod
    def of(cls, key: Key, source: Interface | msgspec.Struct, /, *, name: str | None = None, description: str | None = None, closed: bool = False, toggle: Option[bool] = NOTHING) -> Self:
        """Builds the panel at `key` holding an interface's items or the interface `fielded` derives from a record, prefixing every item key by `key`."""
        held, stated = (source, "") if isinstance(source, Interface) else (fielded(source), option.of_optional(type(source).__doc__).map(inspect.cleandoc).default_value(""))
        prefixed = mapped_interface(
            held,
            lambda socket: msgspec.structs.replace(socket, key=item_key(key, socket.key), name=socket.title),
            lambda panel: msgspec.structs.replace(panel, key=item_key(key, panel.key), name=panel.title),
        )
        return cls(
            key=key, name=name, description=stated if description is None else description, closed=closed, toggle=toggle, outputs=prefixed.outputs, inputs=prefixed.inputs, panels=prefixed.panels
        )


# --- [OPERATIONS] ---------------------------------------------------------------------------


def item_key(*parts: object) -> Key:
    """Joins key path into item key: field descriptors by name, case classes in snake case, other parts as text."""

    def part(value: object) -> str:
        match value:
            case MemberDescriptorType():
                return value.__name__
            case type():
                return "_".join(word.lower() for word in words(value.__name__))
            case _:
                return str(value)

    return "_".join(map(part, parts))


def fielded(record: msgspec.Struct, /) -> Interface:
    """Builds the interface of a record's fields keyed by field name."""

    def filled(owner: msgspec.Struct, path: tuple[str, ...], /) -> Interface:
        fields = record_fields(owner) if not isinstance(owner, Socketed) else ()
        nested = tuple((field.name, value, filled(value, (*path, field.name))) for field, value in fields if nested_record(value))
        sockets = (
            owner.sockets
            if isinstance(owner, Socketed)
            else tuple(socket for field, value in fields if not nested_record(value) for socket in Socket.of(field.name, field.type, getattr(owner, field.name)).to_list())
        )
        return Interface(
            inputs=tuple(msgspec.structs.replace(socket, key=item_key(*path, socket.key), name=socket.title) for socket in sockets) if path else sockets,
            panels=tuple(
                InterfacePanel(
                    key=item_key(*path, name), name=bpy.path.display_name(name) if path else None, description=inspect.cleandoc(type(value).__doc__ or ""), **msgspec.structs.asdict(interface)
                )
                for name, value, interface in nested
            ),
        )

    return filled(record, ())


def decoded[T: msgspec.Struct](record: T, values: Mapping[Key, Value], /, *path: object) -> Outcome[T]:
    """Decodes a record from socket values by field key, a nested record under its field's key, other fields keeping the record's."""

    def held(info: msgspec.inspect.Type, value: Value) -> object:
        match info, value:
            case msgspec.inspect.Metadata(type=inner), _:
                return held(inner, value)
            case msgspec.inspect.EnumType(cls=kind), str(name):
                return MenuItem.member(kind, name).map(lambda member: member.value).default_value(value)
            case _:
                return value

    def rebuilt[S: msgspec.Struct](owner: S, changes: Mapping[str, object]) -> Outcome[S]:
        try:
            return Ok(msgspec.structs.replace(owner, **changes) if changes else owner)
        except (TypeError, ValueError) as error:
            return Error(Fault.of(Reason.INVALID, type(owner), error))

    def updates(owner: msgspec.Struct, names: tuple[str, ...], /) -> Outcome[dict[str, object]]:
        def changed(field: msgspec.structs.FieldInfo, value: object) -> Outcome[tuple[tuple[str, object], ...]]:
            at = item_key(*path, *names, field.name)
            match value:
                case _ if nested_record(value):
                    return updates(value, (*names, field.name)).bind(lambda found: rebuilt(value, found).map(lambda result: ((field.name, result),)) if found else Ok(()))
                case _ if at in values and Socket.of(field.name, field.type).is_some():
                    return (
                        catch(msgspec.convert, exception=msgspec.ValidationError)(held(msgspec.inspect.type_info(field.type), values[at]), field.type)
                        .map_error(partial(Fault.of, Reason.INVALID, type(owner), member=at))
                        .map(lambda found: ((field.name, found),))
                    )
                case _:
                    return Ok(())

        return accumulated(starmap(changed, record_fields(owner))).map(lambda rows: dict(chain.from_iterable(rows)))

    return updates(record, ()).bind(partial(rebuilt, record)) if values else Ok(record)


def record_fields(record: msgspec.Struct, /) -> tuple[tuple[msgspec.structs.FieldInfo, object], ...]:
    """Returns `(field, value)` pairs for a msgspec struct."""
    return tuple((field, getattr(record, field.name)) for field in msgspec.structs.fields(record))


def mapped_interface[I: Interface](interface: I, socket: Callable[[Socket], Socket], panel: Callable[[InterfacePanel], InterfacePanel], /) -> I:
    """Transforms sockets and panels bottom up, preserving root type and every other field."""
    panels = tuple(panel(mapped_interface(child, socket, panel)) for child in interface.panels)
    return msgspec.structs.replace(interface, outputs=tuple(map(socket, interface.outputs)), inputs=tuple(map(socket, interface.inputs)), panels=panels)


def found_item(panel: InterfacePanel, key: Key, /) -> Option[DesiredItem]:
    """Item the panel holds at `key` at any depth."""
    return option.of_optional(next((item for held, item, _, _ in panel.walked() if held == key), None))


def nested_record(value: object, /) -> TypeGuard[msgspec.Struct]:
    """Whether a record field's value is a record whose fields a nested panel holds, excluding node content."""
    return isinstance(value, msgspec.Struct) and not isinstance(value, Content)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["DesiredItem", "Interface", "InterfacePanel", "Socket", "decoded", "fielded", "item_key"]
