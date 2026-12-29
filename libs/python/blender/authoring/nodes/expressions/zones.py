"""Repeat, Closure, Simulation and For Each Element zones as functions over records of inputs, and bundles that carry one along a link."""

from collections.abc import Callable, Mapping
from functools import cached_property
from types import MappingProxyType
from typing import Annotated, Final, TYPE_CHECKING, TypeGuard, TypeIs

import bpy
import msgspec.structs

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.values import Expr, Input, socket_type_of
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.items import ItemCollection, SocketItem, SocketItems
from rasm.nodes.interfaces.socket_types import StructureType
from rasm.nodes.interfaces.sockets import Fixed, Socket, takes_expression, value_types
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [VALUES] ---------------------------------------------------------------------------

DOMAINS: Final = frozenset(item.identifier for item in Descriptor.of(bpy.types.SimulationStateItem, "attribute_domain", bpy.types.EnumProperty).prop.enum_items_static)

# --- [TYPES] ----------------------------------------------------------------------------

type InputRecord = msgspec.Struct | Mapping[str, object] | tuple[object, ...]


class Ports[S: InputRecord](msgspec.Struct, frozen=True, dict=True):
    """A record and the dynamic sockets carrying it in one collection."""

    section: ItemCollection
    record: Final[S]

    @cached_property
    def terms(self) -> tuple[tuple[SocketItem, Input], ...]:
        """Declared items paired with their values in record order."""
        return ports(self.record, domains=self.section in {ItemCollection.STATE, ItemCollection.GENERATION})

    @property
    def inputs(self) -> tuple[tuple[str, Input], ...]:
        """Terms by native collection address."""
        return tuple((self.section.address(item), term) for item, term in self.terms)

    def attached(self, node: Expr, /) -> Expr:
        """Adds the items and their inputs to a node."""
        return msgspec.structs.replace(node, inputs=(*node.inputs, *self.inputs), content=declared(self))

    def read(self, node: Expr, /, structure: Callable[[SocketItem], StructureType] = lambda item: item.structure_type) -> S:
        """Projects the node's sockets into the shape of this record."""
        return filled(self.record, {item.address: node.at(self.section.address(item), item.kind, structure_type=structure(item)) for item, _ in self.terms})


class Closure[I: InputRecord, O: InputRecord](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Native closure value beside records of the types it takes and returns, whatever terms those hold."""

    value: Expr
    arguments: Annotated[I, Fixed]
    results: Annotated[O, Fixed]
    define_signature: bool = False

    @cached_property
    def outputs(self) -> Ports[O]:
        """Result sockets shared by each evaluation."""
        return Ports(ItemCollection.OUTPUT, self.results)

    @cached_property
    def content(self) -> SocketItems:
        """Native items for both sides of the closure."""
        return declared(Ports(ItemCollection.INPUT, self.arguments), self.outputs)

    def __call__(self, arguments: I, /) -> O:
        """Evaluates the closure over a record of terms."""
        inputs = (("Closure", self.value), *Ports(ItemCollection.INPUT, arguments).inputs)
        return self.outputs.read(Expr(kind=bpy.types.NodeEvaluateClosure, inputs=inputs, members={"define_signature": self.define_signature}, content=self.content))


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


def ports(held: object, annotation: object = Input, /, *path: str, domains: bool = False, domain: "rna_enums.AttributeDomainItems | None" = None) -> tuple[tuple[SocketItem, Input], ...]:
    """Every term of a record at any depth beside the item it takes, in the socket class and on the attribute domain its field states."""
    stated = next(filter(attribute_domain, (entry for _, metadata in value_types(annotation) for entry in metadata)), domain) if domains else None
    if not connects(held, annotation):
        return tuple(port for name, (part, kind) in branches(held).items() for port in ports(part, kind, *path, name, domains=domains, domain=stated))

    address = place(*path)
    kind = Socket.of(address, annotation, held).map(lambda socket: socket.base).default_with(lambda: socket_type_of(held))
    structure = held.structure_type if isinstance(held, Expr) else "AUTO"
    return ((SocketItem(bpy.path.display_name(item_key(*path) or address), kind, structure, stated, address), held),)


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


def declared(*records: Ports[InputRecord]) -> SocketItems:
    """Declares the items of each collection in record order."""
    return SocketItems(sections=tuple((record.section, tuple(item for item, _ in record.terms)) for record in records))


# --- [REGIONS]


def region_input(kind: type[bpy.types.Node], key: Identifier | None, /, *inputs: tuple[str, Input]) -> Expr:
    """Enters a region under its saved input key."""
    return Expr(kind=kind, inputs=inputs, key=None if key is None else f"{key}_in", region=object())


def region_output(kind: type[bpy.types.Node], entry: Expr, key: Identifier | None, content: SocketItems, members: Mapping[str, Value], /, *inputs: tuple[str, Input]) -> Expr:
    """Leaves the region an entry opened under the saved output key."""
    return Expr(kind=kind, inputs=inputs, members=members, content=content, key=None if key is None else f"{key}_out", paired=entry)


def carried_zone[S: InputRecord](
    pair: tuple[type[bpy.types.Node], type[bpy.types.Node]],
    section: ItemCollection,
    state: S,
    step: tuple[str, type[bpy.types.NodeSocket]],
    body: Callable[[Expr, S], S],
    key: Identifier | None,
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
    given = Ports(section, state)
    entry = region_input(entering, key, *initial, *given.inputs)
    result = Ports(section, body(entry.at(*step), given.read(entry, structure)))
    return given.read(region_output(leaving, entry, key, declared(given), members, *final, *result.inputs), structure)


def repeat_zone[S: InputRecord](iterations: Input, state: S, body: Callable[[Expr, S], S], /, *, inspection_index: int = 0, key: Identifier | None = None) -> S:
    """Runs a body over the iteration and the state the last one left, a record of terms or one term."""
    pair, initial = (bpy.types.GeometryNodeRepeatInput, bpy.types.GeometryNodeRepeatOutput), (("Iterations", iterations),)
    return carried_zone(pair, ItemCollection.REPEAT, state, ("Iteration", bpy.types.NodeSocketInt), body, key, initial=initial, members={"inspection_index": inspection_index})


def closure_zone[I: InputRecord, O: InputRecord](arguments: I, body: Callable[[I], O], /, *, define_signature: bool = False, key: Identifier | None = None) -> Closure[I, O]:
    """Defines a closure from a body, taking the types of its arguments from a record of terms."""
    entry = region_input(bpy.types.NodeClosureInput, key)
    inputs = Ports(ItemCollection.INPUT, arguments)
    outputs = Ports(ItemCollection.OUTPUT, body(inputs.read(entry)))
    output = region_output(bpy.types.NodeClosureOutput, entry, key, declared(inputs, outputs), {"define_signature": define_signature}, *outputs.inputs)
    return Closure(value=output.at("Closure", bpy.types.NodeSocketClosure), arguments=arguments, results=outputs.record, define_signature=define_signature)


def simulation_zone[S: InputRecord](state: S, body: Callable[[Expr, S], S], /, *, skip: Input = False, key: Identifier | None = None) -> S:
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
    key: Identifier | None = None,
) -> tuple[Expr, M, G]:
    """Returns geometry, per-element values and joined generated records. Each generated geometry precedes its fields. An empty mapping generates nothing."""
    inputs = Ports(ItemCollection.INPUT, fields)
    entry = region_input(bpy.types.GeometryNodeForeachGeometryElementInput, key, ("Geometry", geometry), ("Selection", selection), *inputs.inputs)
    main, generated = body(
        entry.at("Index", bpy.types.NodeSocketInt, structure_type="SINGLE"), None if domain == "CORNER" else entry.at("Element", bpy.types.NodeSocketGeometry), inputs.read(entry, lambda _: "SINGLE")
    )
    values, joined = Ports(ItemCollection.MAIN, main), Ports(ItemCollection.GENERATION, generated)
    members = {"domain": domain, "inspection_index": inspection_index}
    output = region_output(bpy.types.GeometryNodeForeachGeometryElementOutput, entry, key, declared(inputs, values, joined), members, *values.inputs, *joined.inputs)
    generated_fields = joined.read(output, lambda item: "AUTO" if item.kind is bpy.types.NodeSocketGeometry else "FIELD")
    return output.at("Geometry", bpy.types.NodeSocketGeometry), values.read(output, lambda _: "FIELD"), generated_fields


# --- [BUNDLES]


def combine_bundle(values: InputRecord, /, *, define_signature: bool = False) -> Expr:
    """Packs a record of terms into one link."""
    node = Expr(kind=bpy.types.NodeCombineBundle, members={"define_signature": define_signature}, socket="Bundle", socket_type=bpy.types.NodeSocketBundle)
    return Ports(ItemCollection.BUNDLE, values).attached(node)


def separate_bundle[S: InputRecord](bundle: Expr, values: S, /, *, define_signature: bool = False) -> S:
    """Reads a bundle back as a record, whose terms give the type of each item."""
    ports = Ports(ItemCollection.BUNDLE, values)
    return ports.read(Expr(kind=bpy.types.NodeSeparateBundle, inputs=(("Bundle", bundle),), members={"define_signature": define_signature}, content=declared(ports)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Closure", "InputRecord", "closure_zone", "combine_bundle", "foreach_zone", "mapped", "repeat_zone", "separate_bundle", "simulation_zone"]
