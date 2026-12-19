"""Node tree interfaces, socket type rules, session-cached stock-input resolution, live interface addressing, menu items, and interface change rows."""

from abc import abstractmethod
from collections import defaultdict, deque
from collections.abc import Callable, Hashable, Iterable, Iterator, Mapping
from contextlib import ExitStack
from enum import Enum
from functools import partial, reduce
import inspect
from itertools import chain, groupby, islice, starmap, takewhile
from types import MappingProxyType, MemberDescriptorType
from typing import ClassVar, Final, get_args, Literal, override, Protocol, runtime_checkable, Self, TYPE_CHECKING, TypeAliasType, TypeGuard

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block, seq
from expression.extra.result import catch
import msgspec
import msgspec.inspect
import msgspec.structs
import numpy
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.records import accumulated, Fault, joined, Outcome, Reason, typed, words

from ..data.ids.ownership import Mark
from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import converted_value, Descriptor, differing, Value, written
from ..data.rna.paths import rna_definition, RnaPath, subclass
from ..data.rna.properties import titled
from ..data.rna.snapshots import assigned
from ..errors import HostReason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Choice = Enum | type[msgspec.Struct]
type DefaultInput = Literal["VALUE", "INDEX", "ID_OR_INDEX", "NORMAL", "POSITION", "INSTANCE_TRANSFORM", "HANDLE_LEFT", "HANDLE_RIGHT", "SCENE_FRAME", "UNIFORM_IMAGE_COORDINATES", "SELF_OBJECT"]
type DesiredItem = tuple[Socket, Literal["INPUT", "OUTPUT"]] | InterfacePanel
type InterfaceItem = bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel
type StructureType = Literal["AUTO", "DYNAMIC", "FIELD", "GRID", "LIST", "SINGLE"]


@runtime_checkable
class Socketed(Protocol):
    """Record stating the group sockets its fields take (a stock node's settings) in place of the sockets its field types give."""

    @property
    def sockets(self) -> "tuple[Socket, ...]":
        """Group sockets keyed by field name."""
        ...


# --- [CONSTANTS] ------------------------------------------------------------------------

DATA_TYPES: Final[Mapping[type[bpy.types.NodeSocket], "rna_enums.NodeSocketDataTypeItems"]] = MappingProxyType({
    bpy.types.NodeSocketFloat: "FLOAT",
    bpy.types.NodeSocketInt: "INT",
    bpy.types.NodeSocketBool: "BOOLEAN",
    bpy.types.NodeSocketVector: "VECTOR",
    bpy.types.NodeSocketColor: "RGBA",
    bpy.types.NodeSocketRotation: "ROTATION",
    bpy.types.NodeSocketMatrix: "MATRIX",
    bpy.types.NodeSocketString: "STRING",
    bpy.types.NodeSocketMenu: "MENU",
    bpy.types.NodeSocketShader: "SHADER",
    bpy.types.NodeSocketObject: "OBJECT",
    bpy.types.NodeSocketImage: "IMAGE",
    bpy.types.NodeSocketGeometry: "GEOMETRY",
    bpy.types.NodeSocketCollection: "COLLECTION",
    bpy.types.NodeSocketTexture: "TEXTURE",
    bpy.types.NodeSocketMaterial: "MATERIAL",
    bpy.types.NodeSocketBundle: "BUNDLE",
    bpy.types.NodeSocketClosure: "CLOSURE",
    bpy.types.NodeSocketFont: "FONT",
    bpy.types.NodeSocketScene: "SCENE",
    bpy.types.NodeSocketText: "TEXT",
    bpy.types.NodeSocketMask: "MASK",
    bpy.types.NodeSocketSound: "SOUND",
    bpy.types.NodeSocketIntVector3D: "INT_VECTOR",
})

SOCKET_BY_TEMPLATE: Final[Mapping[str, type[bpy.types.NodeSocket]]] = MappingProxyType({
    "VALUE": bpy.types.NodeSocketFloat,
    "INT": bpy.types.NodeSocketInt,
    "BOOLEAN": bpy.types.NodeSocketBool,
    "VECTOR": bpy.types.NodeSocketVector,
    "RGBA": bpy.types.NodeSocketColor,
    "ROTATION": bpy.types.NodeSocketRotation,
    "MATRIX": bpy.types.NodeSocketMatrix,
    "STRING": bpy.types.NodeSocketString,
    "MENU": bpy.types.NodeSocketMenu,
    "SHADER": bpy.types.NodeSocketShader,
    "OBJECT": bpy.types.NodeSocketObject,
    "IMAGE": bpy.types.NodeSocketImage,
    "GEOMETRY": bpy.types.NodeSocketGeometry,
    "COLLECTION": bpy.types.NodeSocketCollection,
    "TEXTURE": bpy.types.NodeSocketTexture,
    "MATERIAL": bpy.types.NodeSocketMaterial,
    "BUNDLE": bpy.types.NodeSocketBundle,
    "CLOSURE": bpy.types.NodeSocketClosure,
    "FONT": bpy.types.NodeSocketFont,
    "SCENE": bpy.types.NodeSocketScene,
    "TEXT": bpy.types.NodeSocketText,
    "MASK": bpy.types.NodeSocketMask,
    "SOUND": bpy.types.NodeSocketSound,
    "INT_VECTOR": bpy.types.NodeSocketIntVector3D,
})

TREES: Final[Mapping[type[bpy.types.Node], type[bpy.types.NodeTree]]] = MappingProxyType({
    bpy.types.CompositorNode: bpy.types.CompositorNodeTree,
    bpy.types.GeometryNode: bpy.types.GeometryNodeTree,
    bpy.types.FunctionNode: bpy.types.GeometryNodeTree,
    bpy.types.ShaderNode: bpy.types.ShaderNodeTree,
    bpy.types.TextureNode: bpy.types.TextureNodeTree,
})

SINGLE_MAX: Final = float(numpy.finfo(numpy.float32).max)

# --- [MODELS] ---------------------------------------------------------------------------

# --- [CONTENT]


class Content(msgspec.Struct, frozen=True, kw_only=True):
    """Node content a node's own members cannot state (ramp stops, curve points, images, groups, menu items, zone items, file output items), each case writing and reading itself."""

    @property
    def digest_form(self) -> object:
        """Builtin form the lowering digest reads."""
        return msgspec.to_builtins(self, enc_hook=str)

    @abstractmethod
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        """Whether the live node holds this content."""

    @abstractmethod
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        """Writes this content onto the live node."""


class ItemContent(Content, frozen=True, kw_only=True):
    """Node content whose items add sockets that links and values address by item key or item name."""

    @abstractmethod
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        """Socket identifiers by the item key or item name the content addresses them through."""

    def directed_sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[str, str]]:
        """Socket identifiers keyed by alias per socket direction (`False` for inputs, `True` for outputs)."""
        shared = self.sockets(live, identity)
        return {False: shared, True: shared}

    def positions(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[int, str]]:
        """Native item identifiers the write retains, by enabled position per output side.

        Raises:
            NotImplementedError: For a case whose sockets follow a group interface in place of native items.
        """
        raise NotImplementedError(type(self).__name__)


class MenuItem(msgspec.Struct, frozen=True, kw_only=True):
    """Menu Switch item."""

    name: str
    description: str = ""

    @classmethod
    def of(cls, choice: Choice, /) -> Self:
        """Builds the item an enum member or union case class selects, a member named by its name in words, a case by its class name in `titled` words and described by its own docstring."""
        match choice:
            case Enum(name=name):
                return cls(name=bpy.path.display_name(name.lower()))
            case _:
                return cls(name=titled(choice), description=option.of_optional(choice.__doc__).map(inspect.cleandoc).default_value(""))

    @staticmethod
    def member[C: Choice](choices: Iterable[C], name: str, /) -> Option[C]:
        """Returns the enum member or case class whose item `of` names `name`, the inverse of `of` over an enum class or a union alias's `get_args(alias.__value__)`."""
        return option.of_optional(next((choice for choice in choices if MenuItem.of(choice).name == name), None))


class MenuItems(ItemContent, frozen=True, kw_only=True):
    """Ordered Menu Switch items, the content a Menu Switch node holds, an absent selection keeping a native one that names an item and taking the first item otherwise."""

    items: tuple[MenuItem, ...]
    selected: MenuItem | None = None
    slot: ClassVar[Key] = "menu_items"

    @staticmethod
    def bound(live: bpy.types.GeometryNodeMenuSwitch, identity: Identity) -> tuple[Mapping[str, Mapping[str, str]], dict[str, bpy.types.NodeEnumItem], bpy.types.NodeInputs, bpy.types.NodeOutputs]:
        """Reads stored request bindings and live output socket inventory from a Menu Switch node."""
        bindings = msgspec.convert(live.get(identity.identifier(MenuItems.slot), {}), dict[str, dict[str, str]])
        match live:
            case bpy.types.GeometryNodeMenuSwitch(inputs=bpy.types.bpy_prop_collection() as inputs, outputs=bpy.types.bpy_prop_collection() as outputs):
                return bindings, {socket.identifier: item for item, socket in zip(live.enum_items, islice(outputs, 1, None))}, inputs, outputs
            case _:
                raise TypeError(live)

    @classmethod
    def of(cls, source: bpy.types.EnumProperty | Iterable[Choice] | TypeAliasType, /) -> Self:
        """Builds items from the RNA enum the menu matches, from enum members or case classes, or from a union alias's cases, each item named and described as `MenuItem.of` states it."""
        match source:
            case bpy.types.EnumProperty(enum_items=items):
                return cls(items=tuple(MenuItem(name=item.name, description=item.description) for item in items))
            case TypeAliasType():
                return cls.of(get_args(source.__value__))
            case _:
                return cls(items=tuple(map(MenuItem.of, source)))

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def matched(switch: bpy.types.GeometryNodeMenuSwitch) -> bool:
            bindings, inventory, inputs, _ = self.bound(switch, identity)
            selection = None if self.selected is None else next((native.name for native, wanted in zip(inventory.values(), self.items) if wanted == self.selected), self.selected.name)
            return (
                len(inventory) == len(self.items)
                and tuple(bindings[identifier]["request"] for identifier in inventory if identifier in bindings) == tuple(item.name for item in self.items)
                and all(native.name == bindings[identifier]["name"] and native.description == wanted.description for (identifier, native), wanted in zip(inventory.items(), self.items))
                and (selection is None or not differing(inputs["Menu"], {("default_value",): selection}))
            )

        return menu_switch(live).map(matched)

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        def written_switch(switch: bpy.types.GeometryNodeMenuSwitch) -> Outcome[None]:
            bindings, inventory, inputs, outputs = self.bound(switch, identity)
            matched = matched_items(((bindings[identifier]["request"], identifier) for identifier in inventory if identifier in bindings), (item.name for item in self.items))
            retained_ids = frozenset(matched)
            names = {identifier: item.name for identifier, item in inventory.items()}
            selected = next((index for index, item in enumerate(self.items) if item == self.selected), None)
            refused = partial(Fault.of, HostReason.REFUSED, switch)

            def retain(wanted: MenuItem, retained: str | None, /) -> tuple[str, dict[str, str], Outcome[object]]:
                item = switch.enum_items[names[retained]] if retained is not None else switch.enum_items.new(wanted.name)
                match retained:
                    case str(held) if item.name != bindings[held]["name"]:
                        item.name = wanted.name
                    case _:
                        pass
                identifier = retained if retained is not None else outputs[len(switch.enum_items)].identifier
                return identifier, {"request": wanted.name, "name": item.name}, written(item, ("description",), wanted.description)

            def reordered() -> Outcome[tuple[dict[str, dict[str, str]], tuple[Outcome[object], ...]]]:
                try:
                    removed = tuple(switch.enum_items[index] for index in reversed(tuple(index for index, identifier in enumerate(inventory) if identifier not in retained_ids)))
                    seq.iter(switch.enum_items.remove)(removed)
                    rows = tuple(map(retain, self.items, matched))
                    kept = {identifier: row for identifier, row, _ in rows}
                    current = (*(identifier for identifier in inventory if identifier in kept), *(identifier for (identifier, _, _), retained in zip(rows, matched) if retained is None))
                    ordered_items(current, kept, switch.enum_items.move)
                    chosen = rows[selected][1]["name"] if selected is not None else self.selected.name if self.selected is not None else None
                    final_choice = (
                        next((item.name for item in switch.enum_items), None)
                        if chosen is None and all(differing(inputs["Menu"], {("default_value",): item.name}) for item in switch.enum_items)
                        else chosen
                    )
                    writes = (*(status for _, _, status in rows), *(written(inputs["Menu"], ("default_value",), name) for name in option.of_optional(final_choice).to_list()))
                    return Ok((kept, writes))
                except (RuntimeError, TypeError, ValueError) as error:
                    return Error(refused(error))

            def stored(kept: dict[str, dict[str, str]], writes: tuple[Outcome[object], ...]) -> Outcome[None]:
                try:
                    switch[identity.identifier(self.slot)] = kept
                except (KeyError, TypeError, ValueError) as error:
                    return accumulated((*writes, Error(refused(error)))).map(lambda _: None)
                return accumulated(writes).map(lambda _: None)

            return reordered().bind(lambda pair: stored(*pair))

        return menu_switch(live).bind(written_switch)

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        match live:
            case bpy.types.GeometryNodeMenuSwitch() as switch:
                bindings, inventory, inputs, outputs = self.bound(switch, identity)
            case _:
                return dict[str, str]()
        fixed = {socket.identifier for socket in chain(inputs, outputs)}
        rows = tuple(
            (name, identifier)
            for name, identifier in chain(
                ((bindings[identifier]["request"], identifier) for identifier in inventory if identifier in bindings), ((item.name, identifier) for identifier, item in inventory.items())
            )
            if name not in fixed
        )
        first = dict(reversed(rows))
        return {name: first[name] for name, _ in rows}

    @override
    def positions(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[int, str]]:
        match live:
            case bpy.types.GeometryNodeMenuSwitch() as switch:
                bindings, inventory, inputs, outputs = self.bound(switch, identity)
            case _:
                return {False: dict[int, str](), True: dict[int, str]()}
        matched = matched_items(((bindings[identifier]["request"], identifier) for identifier in inventory if identifier in bindings), (item.name for item in self.items))
        return {
            output: {
                index: identifier
                for index, identifier in enumerate((
                    sockets[0].identifier,
                    *matched,
                    *(socket.identifier for socket in islice(sockets, 1, None) if socket.identifier not in inventory and socket.enabled),
                ))
                if identifier is not None
            }
            for output, sockets in ((False, inputs), (True, outputs))
        }


# --- [STOCK]


class StockInput(msgspec.Struct, frozen=True, kw_only=True):
    """Input of a stock node class by identifier, whose host declaration a socket takes in place of a stated class."""

    node: type[bpy.types.Node]
    input: str


class StockSpec(msgspec.Struct, frozen=True, kw_only=True):
    """Session-cached host declaration of one `(node_cls, input_id)` stock input resolved strictly on registration, write, or reconcile paths."""

    kind: type[bpy.types.NodeSocket]
    description: str = ""
    min_value: float | None = None
    max_value: float | None = None
    default_value: Value = None


stock_cache: dict[tuple[type[bpy.types.Node], str], StockSpec] = {}


# --- [INTERFACES]


class Socket(msgspec.Struct, frozen=True, kw_only=True):
    """Interface socket by parameter key, supporting Blender 5.4 refined sockets, stock inputs, `default_input`, `structure_type`, and display flags.

    Stock input specifications are resolved strictly during registration, write, or reconcile paths via `warm_stock` / `Interface.warm` and read purely from session cache inside properties.
    """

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
    def declared(self) -> "Socket":
        """Pure session-cache read of a stock input's resolved declaration under stated overrides (never mutates `bpy.data`)."""
        return self.stock.map(lambda stock: applied_stock(self, stock)).default_value(self)

    @property
    def refined(self) -> type[bpy.types.NodeSocket]:
        """Refined socket class read purely from declaration or session cache."""
        match self.kind:
            case StockInput() as stock:
                return applied_stock(self, stock).refined
            case kind:
                return kind

    @property
    def base(self) -> type[bpy.types.NodeSocket]:
        """Base socket class an interface item takes as its socket type."""
        return base_socket(self.refined)

    @property
    def members(self) -> dict[RnaPath, Value]:
        """Interface members by path in write order: subtype, dimensions, finite bounds, default, and Blender 5.4 socket attributes."""
        held = self.declared
        kind = held.refined
        base = base_socket(kind)
        properties = kind.bl_rna.properties
        limited = held.min_value is not None or held.max_value is not None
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
        hide_value = True if held.hide_value is None and held.default_input is not None and held.default_input != "VALUE" else held.hide_value
        return {
            path: value
            for path, value in (
                (("subtype",), subtype),
                (("dimensions",), dimensions),
                (("min_value",), low if held.min_value is None else held.min_value),
                (("max_value",), high if held.max_value is None else held.max_value),
                (("default_value",), held.default_value),
                (("hide_value",), hide_value),
                (("default_input",), held.default_input),
                (("structure_type",), held.structure_type),
                (("hide_in_modifier",), held.hide_in_modifier),
                (("always_expanded",), held.always_expanded),
                (("optional_label",), held.optional_label),
                (("is_panel_toggle",), held.is_panel_toggle),
                (("menu_expanded",), held.menu_expanded),
                (("is_inspect_output",), held.is_inspect_output),
                (("attribute_domain",), held.attribute_domain),
                (("default_attribute_name",), held.default_attribute_name),
            )
            if value is not None
        }

    def warm(self) -> Outcome[None]:
        """Resolves this socket's `StockInput` into the session cache if not yet cached (call only on registration/write/reconcile paths)."""
        return self.stock.map(warm_stock).default_value(Ok(None))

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

    def warm(self) -> Outcome[None]:
        """Resolves every `StockInput` in this interface once per session (strictly on registration, write, or reconcile paths)."""
        return warm_stock(*self.stocks())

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


# --- [ADDRESSING]


class InterfaceKeys(msgspec.Struct, frozen=True, kw_only=True):
    """Stored item keys of one group, under the ID property name the extension holds them in, read once against its live interface items."""

    tree: bpy.types.NodeTree
    slot: str
    stored: Mapping[Key, str | int]
    live: Mapping[str | int, InterfaceItem]

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, identity: Identity, /) -> Self:
        """Reads item identifiers by stored key and live sockets and panels."""
        slot = identity.identifier("interface")
        return cls(
            tree=tree,
            slot=slot,
            stored={row["key"]: row["identifier"] for row in tree.get(slot, ())},
            live={item.identifier: item for item in interface_of(tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel)},
        )

    @property
    def resolved(self) -> dict[Key, InterfaceItem]:
        """Live items by stored key, removed items left out."""
        return {key: self.live[identifier] for key, identifier in self.stored.items() if identifier in self.live}

    @property
    def keys(self) -> dict[str | int, Key]:
        """Stored keys by item identifier."""
        return {identifier: key for key, identifier in self.stored.items()}

    @property
    def sockets(self) -> dict[Key, str]:
        """Live socket identifiers by stored key, panel keys mapping to their toggle sockets."""
        return {key: socket.identifier for key, item in self.resolved.items() for socket in (Some(item) if isinstance(item, bpy.types.NodeTreeInterfaceSocket) else self.toggle(item)).to_list()}

    @staticmethod
    def toggle(item: bpy.types.NodeTreeInterfaceItem) -> Option[bpy.types.NodeTreeInterfaceSocket]:
        """Panel toggle socket, `Nothing` for items without one."""
        match item:
            case bpy.types.NodeTreeInterfacePanel():
                return option.of_optional(next((child for child in item.interface_items if isinstance(child, bpy.types.NodeTreeInterfaceSocket) and child.is_panel_toggle), None))
            case _:
                return NOTHING

    def kept(self, interface: Interface) -> dict[Key, InterfaceItem]:
        """Live items matching item key, side, and toggle presence of `interface`."""
        resolved = self.resolved

        def matched(entry: DesiredItem, item: InterfaceItem) -> bool:
            match entry, item:
                case (Socket(), side), bpy.types.NodeTreeInterfaceSocket():
                    return item.in_out == side
                case InterfacePanel(toggle=toggle), bpy.types.NodeTreeInterfacePanel():
                    return toggle.is_some() == self.toggle(item).is_some()
                case _:
                    return False

        return {key: item for key, entry, _, _ in interface.walked() for item in (resolved.get(key),) if item is not None and matched(entry, item)}

    def retained(self, interface: Interface, /) -> dict[Key, str]:
        """Live socket identifiers by stored key of the items `kept` matches against `interface`."""
        kept = self.kept(interface)
        return {key: identifier for key, identifier in self.sockets.items() if key in kept}

    def item[T: bpy.types.NodeTreeInterfaceItem](self, key: Key, kind: type[T], /) -> Outcome[T]:
        """Live item at stored key as `kind`, `absent` fault naming the key otherwise."""
        return (
            option
            .of_optional(self.stored.get(key))
            .bind(lambda identifier: option.of_optional(self.live.get(identifier)))
            .bind(lambda each: Some(each) if isinstance(each, kind) else NOTHING)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, interface_of(self.tree), member=key))
        )

    def store(self, items: Mapping[Key, str | int], /) -> None:
        """Writes item identifiers by key as the tree's stored list."""
        self.tree[self.slot] = [{"key": key, "identifier": identifier} for key, identifier in items.items()]


class OwnedNodes(msgspec.Struct, frozen=True, kw_only=True):
    """Owned nodes, their interface, and direction-split socket identifiers by item key or name, read once per write phase."""

    interface: InterfaceKeys
    nodes: Mapping[Key, bpy.types.Node]
    sockets: Mapping[Key, Mapping[str, str]]
    directed: Mapping[Key, Mapping[bool, Mapping[str, str]]] = MappingProxyType({})

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, identity: Identity, contents: Mapping[Key, Content] = MappingProxyType({}), /) -> Self:
        """Reads `owned` nodes of tree and their direction-split socket identifiers, by item key on Group Input and Output, by the addressing of the content each node holds otherwise."""
        nodes = owned(tree, identity)
        interface = InterfaceKeys.of(tree, identity)
        own = interface.sockets

        def addressed_directed(key: Key, node: bpy.types.Node) -> Mapping[bool, Mapping[str, str]]:
            match node, contents.get(key):
                case (bpy.types.NodeGroupInput() | bpy.types.NodeGroupOutput(), _):
                    return {False: own, True: own}
                case (_, ItemContent() as content):
                    return content.directed_sockets(node, identity)
                case (bpy.types.GeometryNodeRepeatInput() | bpy.types.NodeClosureInput() | bpy.types.GeometryNodeSimulationInput() | bpy.types.GeometryNodeForeachGeometryElementInput(), _):
                    return {False: node_side_sockets(node.inputs), True: node_side_sockets(node.outputs)}
                case _:
                    return {False: dict[str, str](), True: dict[str, str]()}

        directed = {key: addressed_directed(key, node) for key, node in nodes.items()}
        merged = {key: {**sides[True], **sides[False]} for key, sides in directed.items()}
        return cls(interface=interface, nodes=nodes, sockets=merged, directed=directed)

    def node(self, key: Key) -> Outcome[bpy.types.Node]:
        """Owned node at key, `absent` fault naming key when no node holds it."""
        return option.of_optional(self.nodes.get(key)).to_result_with(lambda: Fault.of(Reason.ABSENT, self.interface.tree.nodes, member=key))

    def socket(self, key: Key, address: str | int, *, output: bool) -> Outcome[bpy.types.NodeSocket]:
        """Live socket of the node at key, addressed by item key, item name, identifier, or enabled position."""
        aliases = self.directed[key][output] if key in self.directed else self.sockets[key]
        return self.node(key).bind(lambda live: socket_at(live.outputs if output else live.inputs, address, aliases))


# --- [CHANGE_ROWS]


class Withdrawn(msgspec.Struct, frozen=True, kw_only=True):
    """Stored item interface drops or redeclares."""

    key: Key

    def applied(self, keyed: OwnedNodes, identity: Identity) -> Outcome[None]:
        """Removes the item and its panel toggle, then its stored key."""
        live = InterfaceKeys.of(keyed.interface.tree, identity)

        def withdrawn(held: bpy.types.NodeTreeInterfaceItem) -> None:
            interface = interface_of(live.tree)
            seq.iter(interface.remove)(live.toggle(held).to_list())
            interface.remove(held)
            live.store({name: identifier for name, identifier in live.stored.items() if name != self.key})

        return live.item(self.key, bpy.types.NodeTreeInterfaceItem).map(withdrawn)


class Declared(msgspec.Struct, frozen=True, kw_only=True):
    """Interface item to create."""

    key: Key
    entry: DesiredItem

    def applied(self, keyed: OwnedNodes, identity: Identity) -> Outcome[None]:
        """Creates the socket (validated via 5.4 `NodeTree.valid_socket_type`), or the panel with its toggle, and stores its key."""
        live = InterfaceKeys.of(keyed.interface.tree, identity)

        def created() -> Outcome[InterfaceItem]:
            interface = interface_of(live.tree)
            refused = partial(Fault.of, HostReason.REFUSED, interface)

            def make_socket(
                name: str, *, description: str = "", in_out: Literal["INPUT", "OUTPUT"] = "INPUT", socket_type: str = "DEFAULT", parent: bpy.types.NodeTreeInterfacePanel | None = None
            ) -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
                try:
                    return Ok(interface.new_socket(name, description=description, in_out=in_out, socket_type=socket_type, parent=parent))  # ty: ignore[invalid-argument-type]
                except TypeError as error:
                    return Error(refused(error))

            def toggled(panel: bpy.types.NodeTreeInterfacePanel, *, value: bool) -> Outcome[None]:
                return make_socket(panel.name, in_out="INPUT", socket_type=rna_definition(bpy.types.NodeSocketBool).identifier, parent=panel).bind(
                    lambda socket: accumulated((written(socket, ("is_panel_toggle",), value=True), written(socket, ("default_value",), value))).map(lambda _: None)
                )

            if isinstance(self.entry, InterfacePanel):
                panel = self.entry
                return (
                    catch(interface.new_panel, exception=TypeError)(panel.title, description=panel.description, default_closed=panel.closed)
                    .map_error(refused)
                    .bind(lambda built: accumulated(toggled(built, value=value) for value in panel.toggle.to_list()).map(lambda _: built))
                )
            socket, side = self.entry
            socket_idname = rna_definition(socket.base).identifier
            if not valid_socket_type(type(live.tree), socket_idname):
                return Error(Fault.of(HostReason.REFUSED, interface, TypeError(f"{type(live.tree).__name__} rejects socket type {socket_idname}")))
            return make_socket(socket.title, description=socket.declared.description, in_out=side, socket_type=socket_idname)

        return created().map(lambda declared: live.store({**live.stored, self.key: declared.identifier}))


class Placed(msgspec.Struct, frozen=True, kw_only=True):
    """Socket type to write and place to move an item to, ahead of node writes reading the sockets they give."""

    key: Key
    kind: Option[type[bpy.types.NodeSocket]] = NOTHING
    place: Option[tuple[Option[Key], int]] = NOTHING

    def applied(self, keyed: OwnedNodes, identity: Identity) -> Outcome[None]:
        """Retypes the item, reading it again under its refined class, then moves it under its panel."""

        def moved(live: InterfaceKeys, parent: Option[Key], position: int) -> Outcome[None]:
            return joined(
                lambda item, panel: catch(interface_of(live.tree).move_to_parent, exception=TypeError)(item, panel, position).map_error(partial(Fault.of, HostReason.REFUSED, interface_of(live.tree))),
                live.item(self.key, bpy.types.NodeTreeInterfaceItem),
                parent.map(lambda key: live.item(key, bpy.types.NodeTreeInterfacePanel)).default_value(Ok(None)),
            )

        retyped = self.kind.map(
            lambda kind: (
                InterfaceKeys
                .of(keyed.interface.tree, identity)
                .item(self.key, bpy.types.NodeTreeInterfaceItem)
                .bind(lambda held: written(held, ("socket_type",), rna_definition(base_socket(kind)).identifier))
            )
        )
        return retyped.default_value(Ok(None)).bind(lambda _: self.place.map(lambda place: moved(InterfaceKeys.of(keyed.interface.tree, identity), *place)).default_value(Ok(None)))


class Restated(msgspec.Struct, frozen=True, kw_only=True):
    """Item parts to write once sockets hold their values."""

    key: Key
    name: Option[str] = NOTHING
    description: Option[str] = NOTHING
    closed: Option[bool] = NOTHING
    toggle: Option[bool] = NOTHING
    members: Mapping[RnaPath, Value] = MappingProxyType({})

    def applied(self, keyed: OwnedNodes, identity: Identity) -> Outcome[None]:
        """Writes name, description, panel state, toggle default, and socket members, re-reading after each RNA-refining property (`dimensions`, `subtype`, `min_value`, `max_value`)."""
        refinements: tuple[RnaPath, ...] = (("dimensions",), ("subtype",), ("min_value",), ("max_value",))
        members = {path: value for path, value in self.members.items() if path not in refinements}

        def item() -> Outcome[bpy.types.NodeTreeInterfaceItem]:
            return InterfaceKeys.of(keyed.interface.tree, identity).item(self.key, bpy.types.NodeTreeInterfaceItem)

        def rest(held: bpy.types.NodeTreeInterfaceItem) -> Outcome[None]:
            return accumulated((
                *(written(held, ("name",), name) for name in self.name.to_list()),
                *(written(held, ("description",), text) for text in self.description.to_list()),
                *(written(held, ("default_closed",), closed) for closed in self.closed.to_list()),
                *(written(toggle, ("default_value",), value) for value in self.toggle.to_list() for toggle in InterfaceKeys.toggle(held).to_list()),
                assigned(held, members),
            )).map(lambda _: None)

        return reduce(
            lambda ready, path: ready.bind(lambda _: item().bind(lambda held: written(held, path, self.members[path])).map(lambda _: None)),
            (path for path in refinements if path in self.members),
            Ok(None),
        ).bind(lambda _: item().bind(rest))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SOCKET_TYPES]


def base_socket(kind: type[bpy.types.NodeSocket]) -> type[bpy.types.NodeSocket]:
    """Returns the native value carrier of a refined builtin socket, retaining basic and custom socket classes."""
    rna = rna_definition(kind)
    prop = catch(rna.properties.__getitem__, exception=KeyError)("default_value").to_option() if kind not in DATA_TYPES and rna.base == rna_definition(bpy.types.NodeSocketStandard) else NOTHING
    match prop:
        case Some(bpy.types.FloatProperty(is_array=True)):
            return bpy.types.NodeSocketVector
        case Some(bpy.types.FloatProperty()):
            return bpy.types.NodeSocketFloat
        case Some(bpy.types.IntProperty(is_array=True)):
            return bpy.types.NodeSocketIntVector3D
        case Some(bpy.types.IntProperty()):
            return bpy.types.NodeSocketInt
        case Some(bpy.types.StringProperty()):
            return bpy.types.NodeSocketString
        case _:
            return kind


def valid_socket_type(tree_kind: type[bpy.types.NodeTree], socket: type[bpy.types.NodeSocket] | str, /) -> bool:
    """Checks whether `tree_kind` accepts `socket` using Blender 5.4's `NodeTree.valid_socket_type(idname)`."""
    idname = socket if isinstance(socket, str) else rna_definition(base_socket(socket)).identifier
    return bool(tree_kind.valid_socket_type(idname))


# --- [STOCK_CACHE]


def stock_spec(stock: StockInput, /) -> Option[StockSpec]:
    """Returns the session-cached host declaration for `stock` without mutating `bpy.data`, Nothing if not yet warmed."""
    return option.of_optional(stock_cache.get((stock.node, stock.input)))


def warm_stock(*stocks: StockInput) -> Outcome[None]:
    """Resolves uncached `StockInput` entries into the session cache using at most one scratch group per tree kind (strictly for registration, write, or reconcile paths)."""
    pending = tuple(dict.fromkeys(stock for stock in stocks if (stock.node, stock.input) not in stock_cache))
    if not pending:
        return Ok(None)

    def tree_for(stock: StockInput) -> Outcome[tuple[type[bpy.types.NodeTree], StockInput]]:
        return (
            option
            .of_optional(next((tree for base, tree in TREES.items() if issubclass(stock.node, base)), None))
            .map(lambda tree_kind: (tree_kind, stock))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, stock.node, member="node tree kind"))
        )

    def resolve_group(tree_kind: type[bpy.types.NodeTree], batch: tuple[StockInput, ...]) -> Outcome[None]:
        with ExitStack() as scratch:

            def inspect_batch(tree: bpy.types.NodeTree) -> Outcome[None]:
                scratch.callback(bpy.data.node_groups.remove, tree)
                entered = tree.nodes.new(rna_definition(bpy.types.NodeGroupInput).identifier)
                created_nodes = {node_cls: tree.nodes.new(rna_definition(node_cls).identifier) for node_cls in dict.fromkeys(stock.node for stock in batch)}

                def resolve_one(stock: StockInput) -> Outcome[None]:
                    node = created_nodes[stock.node]
                    before = frozenset(item.identifier for item in interface_of(tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket))

                    def read_added(target: bpy.types.NodeSocket) -> Outcome[None]:
                        tree.links.new(entered.outputs[-1], target, handle_dynamic_sockets=True)
                        added = tuple(item for item in interface_of(tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.identifier not in before)
                        match added:
                            case (item,):
                                return subclass(bpy.types.NodeSocket, item.bl_socket_idname).map(lambda refined: store_spec(stock, item, refined))
                            case _:
                                return Error(Fault.of(Reason.ABSENT, stock.node, member=f"{stock.input} interface socket"))

                    return socket_at(node.inputs, stock.input).bind(read_added)

                return accumulated(map(resolve_one, batch)).map(lambda _: None)

            return new_group(tree_kind, ".stock").bind(inspect_batch)

    def grouped(pairs: tuple[tuple[type[bpy.types.NodeTree], StockInput], ...]) -> Outcome[None]:
        ordered = sorted(pairs, key=lambda pair: pair[0].__name__)
        return accumulated(resolve_group(tree_kind, tuple(stock for _, stock in members)) for tree_kind, members in groupby(ordered, key=lambda pair: pair[0])).map(lambda _: None)

    return accumulated(map(tree_for, pending)).bind(grouped)


def store_spec(stock: StockInput, item: bpy.types.NodeTreeInterfaceSocket, refined: type[bpy.types.NodeSocket]) -> None:
    """Stores a resolved stock input specification into the session cache."""

    def read(name: str) -> Value:
        return Descriptor.resolve(item, (name,), bpy.types.Property).map(lambda descriptor: descriptor.read(item)).default_value(None)

    low, high = read("min_value"), read("max_value")
    stock_cache[stock.node, stock.input] = StockSpec(
        kind=refined,
        description=item.description,
        min_value=low if isinstance(low, int | float) else None,
        max_value=high if isinstance(high, int | float) else None,
        default_value=read("default_value"),
    )


def template_fallback(stock: StockInput) -> type[bpy.types.NodeSocket]:
    """Pure read-only fallback via `NodeInternal.input_template` when a stock socket is inspected before warming."""
    template_fn = getattr(stock.node, "input_template", None)
    if not callable(template_fn):
        return bpy.types.NodeSocketFloat
    templates = takewhile(lambda tpl: tpl is not None, (template_fn(index) for index in range(256)))
    found = next((tpl for tpl in templates if isinstance(tpl, bpy.types.NodeInternalSocketTemplate) and stock.input in {tpl.identifier, tpl.name}), None)
    return SOCKET_BY_TEMPLATE.get(found.type, bpy.types.NodeSocketFloat) if found is not None else bpy.types.NodeSocketFloat


def applied_stock(socket: Socket, stock: StockInput) -> Socket:
    """Applies session-cached `StockSpec` (or pure read-only template fallback) onto `socket` under stated overrides."""
    match stock_cache.get((stock.node, stock.input)):
        case StockSpec() as spec:
            return msgspec.structs.replace(
                socket,
                kind=spec.kind,
                description=socket.description or spec.description,
                min_value=spec.min_value if socket.min_value is None else socket.min_value,
                max_value=spec.max_value if socket.max_value is None else socket.max_value,
                default_value=spec.default_value if socket.default_value is None else socket.default_value,
            )
        case None:
            return msgspec.structs.replace(socket, kind=template_fallback(stock))


# --- [TREE_HELPERS]


def interface_of(tree: bpy.types.NodeTree, /) -> bpy.types.NodeTreeInterface:
    """Returns tree interface, raising `TypeError` for a tree built without one."""
    match tree.interface:
        case bpy.types.NodeTreeInterface() as interface:
            return interface
        case _:
            raise TypeError(tree)


def new_group[T: bpy.types.NodeTree](kind: type[T], name: str, /) -> Outcome[T]:
    """Creates empty node group of a tree class, `refused` fault for a class the host refuses."""
    refused = partial(Fault.of, HostReason.REFUSED, bpy.data.node_groups)
    identifier = rna_definition(kind).identifier
    return (
        converted_value(identifier, Literal["GeometryNodeTree", "CompositorNodeTree", "ShaderNodeTree", "TextureNodeTree"], bpy.data.node_groups)
        .map_error(lambda _: refused(identifier))
        .bind(lambda tree_type: catch(bpy.data.node_groups.new, exception=TypeError)(name, tree_type).map_error(refused))
        .bind(partial(typed, kind, name))
    )


def node_side_sockets(sockets: Iterable[bpy.types.NodeSocket] | None, /) -> Mapping[str, str]:
    """Maps non-virtual socket names to their first live identifier on one side of a node."""
    pairs = tuple((socket.name, socket.identifier) for socket in (sockets or ()) if socket.name and not isinstance(socket, bpy.types.NodeSocketVirtual))
    return dict(reversed(pairs))


def socket_at(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, identifier: str | int, aliases: Mapping[str, str] = MappingProxyType({}), /) -> Outcome[bpy.types.NodeSocket]:
    """Finds socket by identifier, alias, or enabled position."""
    match identifier:
        case int(position):
            found = Block.of_seq(sockets).filter(lambda socket: socket.enabled).skip(position).try_head()
        case str():
            address = aliases.get(identifier, identifier)
            found = option.of_optional(
                next((socket for socket in sockets if socket.identifier == address), None)
                or next((socket for socket in sockets if not isinstance(socket, bpy.types.NodeSocketVirtual) and socket.name == identifier), None)
            )
    return found.to_result_with(lambda: Fault.of(Reason.ABSENT, sockets, member=identifier))


def matched_items[K: Hashable, T](live: Iterable[tuple[K, T]], requests: Iterable[K], /) -> tuple[T | None, ...]:
    """Matches each request to the next live item with that key in native order."""
    available: defaultdict[K, deque[T]] = defaultdict(deque)
    seq.iter(lambda pair: available[pair[0]].append(pair[1]))(live)
    return tuple(candidates.popleft() if (candidates := available.get(request)) is not None and candidates else None for request in requests)


def ordered_items(live: Iterable[str], desired: Iterable[str], moved: Callable[[int, int], None]) -> None:
    """Moves native items into desired identifier order, retaining every item and its identifier."""
    current = list(live)

    def move(position: int, index: int, /) -> None:
        moved(position, index)
        current.insert(index, current.pop(position))

    seq.iter(lambda pair: move(pair[0], pair[1]))((position, index) for index, identifier in enumerate(desired) if (position := current.index(identifier)) != index)


# --- [KEYS_AND_RECORDS]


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


def owned(tree: bpy.types.NodeTree, identity: Identity) -> dict[Key, bpy.types.Node]:
    """Marked nodes by key, first in tree order over later user copies."""
    marked = [(mark.key, node) for node in tree.nodes for mark in Mark.read(identity, node).to_list()]
    first = dict(reversed(marked))
    return {key: first[key] for key, _ in marked}


def grouped_value(identity: Identity, tree: bpy.types.NodeTree, node: bpy.types.Node, key: Key) -> Outcome[Value]:
    """Reads a group node input value by its group's interface item key."""
    return (
        option
        .of_optional(InterfaceKeys.of(tree, identity).sockets.get(key))
        .to_result_with(partial(Fault.of, Reason.ABSENT, tree, member=key))
        .bind(lambda found: socket_at(node.inputs, found))
        .bind(lambda held: Descriptor.resolve(held, ("default_value",), bpy.types.Property).map(lambda descriptor: descriptor.read(held)))
    )


def interface_sockets(tree: bpy.types.NodeTree, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Iterator[bpy.types.NodeTreeInterfaceSocket]:
    """Reads live interface sockets of one native side in tree order, including panel toggles."""
    return (item for item in interface_of(tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.in_out == side)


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
        if not changes:
            return Ok(owner)
        try:
            return Ok(msgspec.structs.replace(owner, **changes))
        except (TypeError, ValueError) as error:
            return Error(Fault.of(Reason.INVALID, type(owner), error))

    def updates(owner: msgspec.Struct, names: tuple[str, ...], /) -> Outcome[dict[str, object]]:
        fields = record_fields(owner)
        nested = {field.name: updates(value, (*names, field.name)) for field, value in fields if nested_record(value)}

        def changed(field: msgspec.structs.FieldInfo, value: object) -> Outcome[tuple[tuple[str, object], ...]]:
            at = item_key(*path, *names, field.name)
            match value:
                case _ if nested_record(value):
                    return nested[field.name].bind(lambda found: rebuilt(value, found).map(lambda result: ((field.name, result),)) if found else Ok(()))
                case _ if at in values and Socket.of(field.name, field.type).is_some():
                    return (
                        catch(msgspec.convert, exception=msgspec.ValidationError)(held(msgspec.inspect.type_info(field.type), values[at]), field.type)
                        .map_error(partial(Fault.of, Reason.INVALID, type(owner), member=at))
                        .map(lambda found: ((field.name, found),))
                    )
                case _:
                    return Ok(())

        return accumulated(starmap(changed, fields)).map(lambda rows: dict(chain.from_iterable(rows)))

    return updates(record, ()).bind(partial(rebuilt, record)) if values else Ok(record)


# --- [HELPERS]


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


def menu_switch(live: bpy.types.Node) -> Outcome[bpy.types.GeometryNodeMenuSwitch]:
    """Node as Menu Switch, else `absent` fault naming its items."""
    return option.of_optional(try_downcast(bpy.types.GeometryNodeMenuSwitch, live)).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member="enum_items"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DATA_TYPES",
    "Choice",
    "Content",
    "Declared",
    "DefaultInput",
    "DesiredItem",
    "Interface",
    "InterfaceItem",
    "InterfaceKeys",
    "InterfacePanel",
    "ItemContent",
    "MenuItem",
    "MenuItems",
    "OwnedNodes",
    "Placed",
    "Restated",
    "Socket",
    "StockInput",
    "StockSpec",
    "StructureType",
    "Withdrawn",
    "base_socket",
    "decoded",
    "fielded",
    "grouped_value",
    "interface_of",
    "interface_sockets",
    "item_key",
    "matched_items",
    "new_group",
    "node_side_sockets",
    "ordered_items",
    "owned",
    "socket_at",
    "stock_spec",
    "valid_socket_type",
    "warm_stock",
]
