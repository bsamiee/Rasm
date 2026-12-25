"""Loops and closures over records of named values."""

from collections.abc import Callable
from types import MappingProxyType
from typing import TYPE_CHECKING

import bpy
from expression import NOTHING, Option, Some
import msgspec.structs

from rasm.datablocks.ids.marks import Key
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.graphs.topology import Members
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.interfaces.sockets import StructureType
from rasm.nodes.interfaces.zones import SocketItem, ZoneItems, ZoneSection

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Closure[I: msgspec.Struct, O: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True):
    """Native closure value beside records of the types it takes and returns, whatever terms those hold."""

    value: Expr
    arguments: I
    results: O
    define_signature: bool = False

    def __call__(self, arguments: I, /) -> O:
        """Evaluates the closure over a record of terms."""
        content = ZoneItems(sections=((ZoneSection.INPUT, items(self.arguments)), (ZoneSection.OUTPUT, items(self.results))))
        members = {"define_signature": self.define_signature}
        node = Expr(kind=bpy.types.NodeEvaluateClosure, inputs=(("Closure", self.value), *wired(ZoneSection.INPUT, arguments)), members=members, content=Some(content))
        return projected(self.results, node, ZoneSection.OUTPUT)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RECORDS]


def ports(held: msgspec.Struct, /, *path: str, domain: "rna_enums.AttributeDomainItems | None" = None) -> tuple[tuple[SocketItem, Expr], ...]:
    """Every term of a record at any depth beside the item it takes, a field annotated with an attribute domain captured on it."""
    match held:
        case Expr(socket_type=kind, structure_type=structure):
            key = item_key(*path) if path else "value"
            return ((SocketItem(bpy.path.display_name(key), kind, structure, domain, key), held),)
        case _:
            return tuple(
                port
                for field in msgspec.structs.fields(held)
                for name in (getattr(field.type, "__metadata__", ()),)
                for port in ports(getattr(held, field.name), *path, field.name, domain=next((entry for entry in name if isinstance(entry, str)), domain))
            )


def items(held: msgspec.Struct, /) -> tuple[SocketItem, ...]:
    """Items a record takes in a native collection."""
    return tuple(item for item, _ in ports(held))


def wired(section: ZoneSection, held: msgspec.Struct, /) -> tuple[tuple[str, Term], ...]:
    """Terms of a record at the sockets of a native collection."""
    return tuple((section.address(item), term) for item, term in ports(held))


def mapped[S: msgspec.Struct](held: S, apply: Callable[[Expr], Expr], /) -> S:
    """The same record with every term replaced."""
    changes = msgspec.structs.asdict(apply(held)) if isinstance(held, Expr) else {field.name: mapped(getattr(held, field.name), apply) for field in msgspec.structs.fields(held)}
    return msgspec.structs.replace(held, **changes)


def projected[S: msgspec.Struct](held: S, node: Expr, section: ZoneSection, /, *path: str, structure_type: StructureType | None = None) -> S:
    """The same record, each term read from the node socket that carries it."""
    match held:
        case Expr():
            ((item, _),) = ports(held, *path)
            changes = msgspec.structs.asdict(node.at(section.address(item), item.kind, structure_type=structure_type or item.structure_type))
        case _:
            changes = {field.name: projected(getattr(held, field.name), node, section, *path, field.name, structure_type=structure_type) for field in msgspec.structs.fields(held)}
    return msgspec.structs.replace(held, **changes)


# --- [REGIONS]


def region_input(kind: type[bpy.types.Node], key: Option[Key], /, *inputs: tuple[str, Term]) -> Expr:
    """Enters a region under its saved input key."""
    return Expr(kind=kind, inputs=inputs, key=key.map(lambda base: f"{base}_in"))


def region_output(kind: type[bpy.types.Node], entry: Expr, key: Option[Key], content: ZoneItems, members: Members, /, *inputs: tuple[str, Term]) -> Expr:
    """Leaves the region an entry opened under the saved output key."""
    return Expr(kind=kind, inputs=inputs, members=members, content=Some(content), key=key.map(lambda base: f"{base}_out"), paired=Some(entry))


def carried_zone[S: msgspec.Struct](
    pair: tuple[type[bpy.types.Node], type[bpy.types.Node]],
    section: ZoneSection,
    state: S,
    step: tuple[str, type[bpy.types.NodeSocket]],
    body: Callable[[Expr, S], S],
    key: Option[Key],
    /,
    *,
    initial: tuple[tuple[str, Term], ...] = (),
    final: tuple[tuple[str, Term], ...] = (),
    members: Members = MappingProxyType({}),
) -> S:
    """Carries a record from a paired entry through a body to its exit."""
    entering, leaving = pair
    entry = region_input(entering, key, *initial, *wired(section, state))
    result = body(entry.at(*step), projected(state, entry, section))
    return projected(state, region_output(leaving, entry, key, ZoneItems.of(section, items(state)), members, *final, *wired(section, result)), section)


def repeat_zone[S: msgspec.Struct](iterations: Term, state: S, body: Callable[[Expr, S], S], /, *, inspection_index: int = 0, key: Option[Key] = NOTHING) -> S:
    """Runs a body over the iteration and the state the last one left, a record of terms or one term."""
    return carried_zone(
        (bpy.types.GeometryNodeRepeatInput, bpy.types.GeometryNodeRepeatOutput),
        ZoneSection.REPEAT,
        state,
        ("Iteration", bpy.types.NodeSocketInt),
        body,
        key,
        initial=(("Iterations", iterations),),
        members={"inspection_index": inspection_index},
    )


def closure_zone[I: msgspec.Struct, O: msgspec.Struct](arguments: I, body: Callable[[I], O], /, *, define_signature: bool = False, key: Option[Key] = NOTHING) -> Closure[I, O]:
    """Defines a closure from a body, taking the types of its arguments from a record of terms."""
    entry = region_input(bpy.types.NodeClosureInput, key)
    results = body(projected(arguments, entry, ZoneSection.INPUT))
    content = ZoneItems(sections=((ZoneSection.INPUT, items(arguments)), (ZoneSection.OUTPUT, items(results))))
    output = region_output(bpy.types.NodeClosureOutput, entry, key, content, {"define_signature": define_signature}, *wired(ZoneSection.OUTPUT, results))
    return Closure(value=output.at("Closure", bpy.types.NodeSocketClosure), arguments=arguments, results=results, define_signature=define_signature)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Closure", "closure_zone", "mapped", "repeat_zone"]
