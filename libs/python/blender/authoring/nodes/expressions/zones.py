"""Repeat, Closure, Simulation and For Each Element zones as functions over records of inputs, and bundles that carry one along a link."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Annotated, Final, TYPE_CHECKING, TypeGuard, TypeIs

import bpy
from expression import NOTHING, Option, Some
import msgspec.structs

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.values import Expr, Input, socket_type_of
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.items import ItemCollection, SocketItem, SocketItems
from rasm.nodes.interfaces.socket_types import base_socket, DATA_TYPES, StructureType
from rasm.nodes.interfaces.sockets import Fixed, Socket, takes_expression, value_types
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [VALUES] ---------------------------------------------------------------------------

DOMAINS: Final = frozenset(item.identifier for item in Descriptor.of(bpy.types.SimulationStateItem, "attribute_domain", bpy.types.EnumProperty).prop.enum_items_static)
DOMAIN_SECTIONS: Final = frozenset({ItemCollection.STATE, ItemCollection.GENERATION})

# --- [TYPES] ----------------------------------------------------------------------------

type InputRecord = msgspec.Struct | Mapping[str, object] | tuple[object, ...]


class Closure[I: InputRecord, O: InputRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Native closure value beside records of the types it takes and returns, whatever terms those hold."""

    value: Expr
    arguments: Annotated[I, Fixed]
    results: Annotated[O, Fixed]
    define_signature: bool = False

    @property
    def content(self) -> Option[SocketItems]:
        """Items a definition and an evaluation of the closure share."""
        return declared((ItemCollection.INPUT, self.arguments), (ItemCollection.OUTPUT, self.results))

    def __call__(self, arguments: I, /) -> O:
        """Evaluates the closure over a record of terms."""
        inputs = (("Closure", self.value), *wired(ItemCollection.INPUT, arguments))
        return projected(self.results, Expr(kind=bpy.types.NodeEvaluateClosure, inputs=inputs, members={"define_signature": self.define_signature}, content=self.content), ItemCollection.OUTPUT)


class ForeachResult[M: InputRecord, G: InputRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Original geometry with the record of each element, and the joined records the bodies generated."""

    geometry: Expr
    main: M
    generated: G


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RECORDS]


def attribute_domain(entry: object, /) -> TypeIs["rna_enums.AttributeDomainItems"]:
    """Whether metadata names a domain attributes live on."""
    return isinstance(entry, str) and entry in DOMAINS


def branches(held: object, /) -> Mapping[str, tuple[object, object]]:
    """Parts of a record, mapping or tuple of terms beside their annotations, those marked `Fixed` aside, empty for a term."""
    match held:
        case Expr():
            return {}
        case msgspec.Struct():
            return {field.name: (getattr(held, field.name), field.type) for field in msgspec.structs.fields(held) if not any(Fixed in metadata for _, metadata in value_types(field.type))}
        case Mapping():
            return {str(name): (part, Input) for name, part in held.items()}
        case tuple() if any(isinstance(part, msgspec.Struct | Mapping | tuple) for part in held):
            return {str(index): (part, Input) for index, part in enumerate(held, 1)}
        case _:
            return {}


def connects(held: object, annotation: object, /) -> TypeGuard[Input]:
    """Whether a value is a term, a constant being one where its field takes expressions as well."""
    constant = isinstance(held, bool | int | float | str | tuple) and not branches(held)
    return isinstance(held, Expr) or (constant and takes_expression(annotation))


def place(*path: str) -> Identifier:
    """Address of a term by its path in a record."""
    return ".".join(path) or "value"


def ports(held: object, annotation: object = Input, /, *path: str, domain: "rna_enums.AttributeDomainItems | None" = None) -> tuple[tuple[SocketItem, Input], ...]:
    """Every term of a record at any depth beside the item it takes, in the socket class and on the attribute domain its field states."""
    stated = next(filter(attribute_domain, (entry for _, metadata in value_types(annotation) for entry in metadata)), domain)
    if not connects(held, annotation):
        return tuple(port for name, (part, kind) in branches(held).items() for port in ports(part, kind, *path, name, domain=stated))

    kind = Socket.of(place(*path), annotation, held).map(lambda socket: socket.base).default_with(lambda: socket_type_of(held))
    structure = held.structure_type if isinstance(held, Expr) else "AUTO"
    return ((SocketItem(bpy.path.display_name(item_key(*path) or place()), kind, structure, stated, place(*path)), held),)


def filled[S](held: S, terms: Mapping[Identifier, Expr], /, *path: str) -> S:
    """The same record with the term of each place."""
    changes = {name: terms.get(place(*path, name)) or filled(part, terms, *path, name) for name, (part, _) in branches(held).items()}
    match held:
        case Expr():
            return msgspec.structs.replace(held, **msgspec.structs.asdict(terms[place(*path)]))
        case msgspec.Struct():
            return msgspec.structs.replace(held, **changes)
        case dict():
            return type(held)(**changes)
        case MappingProxyType():
            return type(held)(dict[object, object](changes.items()))
        case tuple() if changes:
            return type(held)(changes.values())
        case _:
            return held


def mapped[S: InputRecord](held: S, apply: Callable[[Input], Expr], /) -> S:
    """The same record with every term replaced."""
    return filled(held, {item.address: apply(term) for item, term in ports(held)})


# --- [ITEMS]


def items(section: ItemCollection, held: InputRecord, /) -> tuple[SocketItem, ...]:
    """Items a record takes in a native collection, with a domain where the collection evaluates fields itself."""
    return tuple(item if section in DOMAIN_SECTIONS else msgspec.structs.replace(item, domain=None) for item, _ in ports(held))


def declared(*records: tuple[ItemCollection, InputRecord]) -> Option[SocketItems]:
    """Native collections holding the items of a record each."""
    return Some(SocketItems(sections=tuple((section, items(section, held)) for section, held in records)))


def wired(section: ItemCollection, held: InputRecord, /) -> tuple[tuple[str, Input], ...]:
    """Inputs of a record at the sockets of a native collection."""
    return tuple((section.address(item), term) for item, term in ports(held))


def itemized(node: Expr, section: ItemCollection, held: InputRecord, /) -> Expr:
    """The same node taking every term of a record in a native collection."""
    return msgspec.structs.replace(node, inputs=(*node.inputs, *wired(section, held)), content=declared((section, held)))


def projected[S: InputRecord](held: S, node: Expr, section: ItemCollection, structure: Callable[[SocketItem], StructureType] = lambda item: item.structure_type, /) -> S:
    """The same record, each term read from the node socket that carries it."""
    return filled(held, {item.address: node.at(section.address(item), item.kind, structure_type=structure(item)) for item in items(section, held)})


# --- [REGIONS]


def region_input(kind: type[bpy.types.Node], key: Option[Identifier], /, *inputs: tuple[str, Input]) -> Expr:
    """Enters a region under its saved input key."""
    return Expr(kind=kind, inputs=inputs, key=key.map(lambda base: f"{base}_in"), region=object())


def region_output(kind: type[bpy.types.Node], entry: Expr, key: Option[Identifier], content: Option[SocketItems], members: Mapping[str, Value], /, *inputs: tuple[str, Input]) -> Expr:
    """Leaves the region an entry opened under the saved output key."""
    return Expr(kind=kind, inputs=inputs, members=members, content=content, key=key.map(lambda base: f"{base}_out"), paired=Some(entry))


def carried_zone[S: InputRecord](
    pair: tuple[type[bpy.types.Node], type[bpy.types.Node]],
    section: ItemCollection,
    state: S,
    step: tuple[str, type[bpy.types.NodeSocket]],
    body: Callable[[Expr, S], S],
    key: Option[Identifier],
    /,
    *,
    initial: tuple[tuple[str, Input], ...] = (),
    final: tuple[tuple[str, Input], ...] = (),
    members: Mapping[str, Value] = MappingProxyType({}),
) -> S:
    """Carries a record from a paired entry through a body to its exit, a single value free to come back as a field."""

    def structure(item: SocketItem, /) -> StructureType:
        return "AUTO" if item.structure_type == "SINGLE" else item.structure_type

    entering, leaving = pair
    entry = region_input(entering, key, *initial, *wired(section, state))
    result = body(entry.at(*step), projected(state, entry, section, structure))
    return projected(state, region_output(leaving, entry, key, declared((section, state)), members, *final, *wired(section, result)), section, structure)


def repeat_zone[S: InputRecord](iterations: Input, state: S, body: Callable[[Expr, S], S], /, *, inspection_index: int = 0, key: Option[Identifier] = NOTHING) -> S:
    """Runs a body over the iteration and the state the last one left, a record of terms or one term."""
    pair, initial = (bpy.types.GeometryNodeRepeatInput, bpy.types.GeometryNodeRepeatOutput), (("Iterations", iterations),)
    return carried_zone(pair, ItemCollection.REPEAT, state, ("Iteration", bpy.types.NodeSocketInt), body, key, initial=initial, members={"inspection_index": inspection_index})


def closure_zone[I: InputRecord, O: InputRecord](arguments: I, body: Callable[[I], O], /, *, define_signature: bool = False, key: Option[Identifier] = NOTHING) -> Closure[I, O]:
    """Defines a closure from a body, taking the types of its arguments from a record of terms."""
    entry = region_input(bpy.types.NodeClosureInput, key)
    closure = Closure(value=entry, arguments=arguments, results=body(projected(arguments, entry, ItemCollection.INPUT)), define_signature=define_signature)
    output = region_output(bpy.types.NodeClosureOutput, entry, key, closure.content, {"define_signature": define_signature}, *wired(ItemCollection.OUTPUT, closure.results))
    return msgspec.structs.replace(closure, value=output.at("Closure", bpy.types.NodeSocketClosure))


def simulation_zone[S: InputRecord](state: S, body: Callable[[Expr, S], S], /, *, skip: Input = False, key: Option[Identifier] = NOTHING) -> S:
    """Carries a record through frame updates, the body reading the seconds since the last one, a field stored on the domain its annotation names, points without one."""
    pair = (bpy.types.GeometryNodeSimulationInput, bpy.types.GeometryNodeSimulationOutput)
    return carried_zone(pair, ItemCollection.STATE, state, ("Delta Time", bpy.types.NodeSocketFloat), body, key, final=(("Skip", skip),))


def foreach_zone[S: InputRecord, M: InputRecord, G: InputRecord](
    geometry: Input,
    fields: S,
    body: Callable[[Expr, Expr | None, S], tuple[M, G]],
    /,
    *,
    domain: "rna_enums.AttributeDomainItems" = "POINT",
    selection: Input = True,
    inspection_index: int = 0,
    key: Option[Identifier] = NOTHING,
) -> ForeachResult[M, G]:
    """Applies a body on selected elements, which returns a record for the element and one of generated geometry, each followed by its fields, an empty mapping for none."""
    entry = region_input(bpy.types.GeometryNodeForeachGeometryElementInput, key, ("Geometry", geometry), ("Selection", selection), *wired(ItemCollection.INPUT, fields))
    main, generated = body(
        entry.at("Index", bpy.types.NodeSocketInt, structure_type="SINGLE"),
        None if domain == "CORNER" else entry.at("Element", bpy.types.NodeSocketGeometry),
        projected(fields, entry, ItemCollection.INPUT, lambda _: "SINGLE"),
    )
    content = declared((ItemCollection.INPUT, fields), (ItemCollection.MAIN, main), (ItemCollection.GENERATION, generated))
    members, results = {"domain": domain, "inspection_index": inspection_index}, (*wired(ItemCollection.MAIN, main), *wired(ItemCollection.GENERATION, generated))
    output = region_output(bpy.types.GeometryNodeForeachGeometryElementOutput, entry, key, content, members, *results)
    return ForeachResult(
        geometry=output.at("Geometry", bpy.types.NodeSocketGeometry),
        main=projected(main, output, ItemCollection.MAIN, lambda _: "FIELD"),
        generated=projected(generated, output, ItemCollection.GENERATION, lambda item: "AUTO" if item.kind is bpy.types.NodeSocketGeometry else "FIELD"),
    )


# --- [BUNDLES]


def combine_bundle(values: InputRecord, /, *, define_signature: bool = False) -> Expr:
    """Packs a record of terms into one link."""
    node = Expr(kind=bpy.types.NodeCombineBundle, members={"define_signature": define_signature}, socket="Bundle", socket_type=bpy.types.NodeSocketBundle)
    return itemized(node, ItemCollection.BUNDLE, values)


def separate_bundle[S: InputRecord](bundle: Expr, values: S, /, *, define_signature: bool = False) -> S:
    """Reads a bundle back as a record, whose terms give the type of each item."""
    section = ItemCollection.BUNDLE
    return projected(values, Expr(kind=bpy.types.NodeSeparateBundle, inputs=(("Bundle", bundle),), members={"define_signature": define_signature}, content=declared((section, values))), section)


def get_bundle_item(bundle: Expr, path: Input, socket_type: type[bpy.types.NodeSocket], /, *, remove: Input = False, structure_type: StructureType = "AUTO") -> Expr:
    """Reads a typed bundle item by path, with the bundle at output `Bundle` and whether it held the item at `Exists`."""
    return Expr(
        kind=bpy.types.NodeGetBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Remove", remove)),
        members={"socket_type": DATA_TYPES[base_socket(socket_type)], "structure_type": structure_type},
        socket="Item",
        socket_type=socket_type,
        structure_type=structure_type,
    )


def store_bundle_item(bundle: Expr, path: Input, item: Input, /, *, structure_type: StructureType = "AUTO") -> Expr:
    """Stores a value at a bundle path."""
    return Expr(
        kind=bpy.types.NodeStoreBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Item", item)),
        members={"socket_type": DATA_TYPES[socket_type_of(item)], "structure_type": structure_type},
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Closure",
    "ForeachResult",
    "InputRecord",
    "closure_zone",
    "combine_bundle",
    "foreach_zone",
    "get_bundle_item",
    "mapped",
    "repeat_zone",
    "separate_bundle",
    "simulation_zone",
    "store_bundle_item",
]
