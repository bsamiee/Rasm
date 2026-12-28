"""Loops and closures over records of named terms."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Annotated, Final, TYPE_CHECKING, TypeGuard, TypeIs

import bpy
from expression import NOTHING, Option, Some
import msgspec.structs

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.expressions.terms import Expr, Term, widest
from rasm.nodes.graphs.topology import End, Members
from rasm.nodes.interfaces.ports import Fixed, Socket, value_types
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.interfaces.sockets import StructureType
from rasm.nodes.interfaces.zones import SocketItem, ZoneItems, ZoneSection
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

DOMAINS: Final = frozenset(item.identifier for item in Descriptor.of(bpy.types.SimulationStateItem, ("attribute_domain",), bpy.types.EnumProperty).prop.enum_items_static)
DOMAIN_SECTIONS: Final = frozenset({ZoneSection.STATE, ZoneSection.GENERATION})

# --- [TYPES] ----------------------------------------------------------------------------

type Terms = msgspec.Struct | Mapping[str, object] | tuple[object, ...]


class Closure[I: Terms, O: Terms](msgspec.Struct, frozen=True, kw_only=True):
    """Native closure value beside records of the types it takes and returns, whatever terms those hold."""

    value: Expr
    arguments: Annotated[I, Fixed]
    results: Annotated[O, Fixed]
    define_signature: bool = False

    @property
    def content(self) -> Option[ZoneItems]:
        """Items a definition and an evaluation of the closure share."""
        return declared((ZoneSection.INPUT, self.arguments), (ZoneSection.OUTPUT, self.results))

    def __call__(self, arguments: I, /) -> O:
        """Evaluates the closure over a record of terms."""
        inputs = (("Closure", self.value), *wired(ZoneSection.INPUT, arguments))
        return projected(self.results, Expr(kind=bpy.types.NodeEvaluateClosure, inputs=inputs, members={"define_signature": self.define_signature}, content=self.content), ZoneSection.OUTPUT)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RECORDS]


def attribute_domain(entry: object, /) -> TypeIs["rna_enums.AttributeDomainItems"]:
    """Whether metadata names a domain attributes live on."""
    return isinstance(entry, str) and entry in DOMAINS


def branches(held: object, /) -> Mapping[str, tuple[object, object]]:
    """Parts of a record, mapping or tuple of terms beside their annotations, those marked `Fixed` aside, empty for a term."""
    match held:
        case Expr() | End():
            return {}
        case msgspec.Struct():
            return {field.name: (getattr(held, field.name), field.type) for field in msgspec.structs.fields(held) if not any(Fixed in metadata for _, metadata in value_types(field.type))}
        case Mapping():
            return {str(name): (part, Term) for name, part in held.items()}
        case tuple() if any(isinstance(part, msgspec.Struct | Mapping | tuple) for part in held):
            return {str(index): (part, Term) for index, part in enumerate(held, 1)}
        case _:
            return {}


def connects(held: object, annotation: object, /) -> TypeGuard[Term]:
    """Whether a value is a term, a constant being one where its field takes expressions as well."""
    constant = isinstance(held, bool | int | float | str | tuple) and not branches(held)
    return isinstance(held, Expr | End) or (constant and any(kind is Expr for kind, _ in value_types(annotation)))


def place(*path: str) -> Identifier:
    """Address of a term by its path in a record."""
    return ".".join(path) or "value"


def ports(held: object, annotation: object = Term, /, *path: str, domain: "rna_enums.AttributeDomainItems | None" = None) -> tuple[tuple[SocketItem, Term], ...]:
    """Every term of a record at any depth beside the item it takes, in the socket class and on the attribute domain its field states."""
    stated = next(filter(attribute_domain, (entry for _, metadata in value_types(annotation) for entry in metadata)), domain)
    if not connects(held, annotation):
        return tuple(port for name, (part, kind) in branches(held).items() for port in ports(part, kind, *path, name, domain=stated))

    kind = Socket.of(place(*path), annotation, held).map(lambda socket: socket.base).default_with(lambda: widest(held))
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


def mapped[S: Terms](held: S, apply: Callable[[Term], Expr], /) -> S:
    """The same record with every term replaced."""
    return filled(held, {item.address: apply(term) for item, term in ports(held)})


# --- [ITEMS]


def items(section: ZoneSection, held: Terms, /) -> tuple[SocketItem, ...]:
    """Items a record takes in a native collection, with a domain where the collection evaluates fields itself."""
    return tuple(item if section in DOMAIN_SECTIONS else msgspec.structs.replace(item, domain=None) for item, _ in ports(held))


def declared(*records: tuple[ZoneSection, Terms]) -> Option[ZoneItems]:
    """Native collections holding the items of a record each."""
    return Some(ZoneItems(sections=tuple((section, items(section, held)) for section, held in records)))


def wired(section: ZoneSection, held: Terms, /) -> tuple[tuple[str, Term], ...]:
    """Terms of a record at the sockets of a native collection."""
    return tuple((section.address(item), term) for item, term in ports(held))


def itemized(node: Expr, section: ZoneSection, held: Terms, /) -> Expr:
    """The same node taking every term of a record in a native collection."""
    return msgspec.structs.replace(node, inputs=(*node.inputs, *wired(section, held)), content=declared((section, held)))


def projected[S: Terms](held: S, node: Expr, section: ZoneSection, structure: Callable[[SocketItem], StructureType] = lambda item: item.structure_type, /) -> S:
    """The same record, each term read from the node socket that carries it."""
    return filled(held, {item.address: node.at(section.address(item), item.kind, structure_type=structure(item)) for item in items(section, held)})


# --- [REGIONS]


def region_input(kind: type[bpy.types.Node], key: Option[Identifier], /, *inputs: tuple[str, Term]) -> Expr:
    """Enters a region under its saved input key."""
    return Expr(kind=kind, inputs=inputs, key=key.map(lambda base: f"{base}_in"))


def region_output(kind: type[bpy.types.Node], entry: Expr, key: Option[Identifier], content: Option[ZoneItems], members: Members, /, *inputs: tuple[str, Term]) -> Expr:
    """Leaves the region an entry opened under the saved output key."""
    return Expr(kind=kind, inputs=inputs, members=members, content=content, key=key.map(lambda base: f"{base}_out"), paired=Some(entry))


def carried_zone[S: Terms](
    pair: tuple[type[bpy.types.Node], type[bpy.types.Node]],
    section: ZoneSection,
    state: S,
    step: tuple[str, type[bpy.types.NodeSocket]],
    body: Callable[[Expr, S], S],
    key: Option[Identifier],
    /,
    *,
    initial: tuple[tuple[str, Term], ...] = (),
    final: tuple[tuple[str, Term], ...] = (),
    members: Members = MappingProxyType({}),
) -> S:
    """Carries a record from a paired entry through a body to its exit, a single value free to come back as a field."""

    def structure(item: SocketItem, /) -> StructureType:
        return "AUTO" if item.structure_type == "SINGLE" else item.structure_type

    entering, leaving = pair
    entry = region_input(entering, key, *initial, *wired(section, state))
    result = body(entry.at(*step), projected(state, entry, section, structure))
    return projected(state, region_output(leaving, entry, key, declared((section, state)), members, *final, *wired(section, result)), section, structure)


def repeat_zone[S: Terms](iterations: Term, state: S, body: Callable[[Expr, S], S], /, *, inspection_index: int = 0, key: Option[Identifier] = NOTHING) -> S:
    """Runs a body over the iteration and the state the last one left, a record of terms or one term."""
    pair, initial = (bpy.types.GeometryNodeRepeatInput, bpy.types.GeometryNodeRepeatOutput), (("Iterations", iterations),)
    return carried_zone(pair, ZoneSection.REPEAT, state, ("Iteration", bpy.types.NodeSocketInt), body, key, initial=initial, members={"inspection_index": inspection_index})


def closure_zone[I: Terms, O: Terms](arguments: I, body: Callable[[I], O], /, *, define_signature: bool = False, key: Option[Identifier] = NOTHING) -> Closure[I, O]:
    """Defines a closure from a body, taking the types of its arguments from a record of terms."""
    entry = region_input(bpy.types.NodeClosureInput, key)
    closure = Closure(value=entry, arguments=arguments, results=body(projected(arguments, entry, ZoneSection.INPUT)), define_signature=define_signature)
    output = region_output(bpy.types.NodeClosureOutput, entry, key, closure.content, {"define_signature": define_signature}, *wired(ZoneSection.OUTPUT, closure.results))
    return msgspec.structs.replace(closure, value=output.at("Closure", bpy.types.NodeSocketClosure))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Closure", "Terms", "closure_zone", "mapped", "repeat_zone"]
