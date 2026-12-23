"""Shared repeat and closure expressions over paired nodes."""

from collections.abc import Callable, Iterable, Mapping
from types import MappingProxyType

import bpy
from expression import NOTHING, Option, Some
import msgspec

from rasm.datablocks.ids.marks import Key
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.graphs.topology import Members
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.sockets import StructureType
from rasm.nodes.interfaces.zones import SocketItem, ZoneItems, ZoneSection

# --- [TYPES] ----------------------------------------------------------------------------


class ClosureSignature(msgspec.Struct, frozen=True, kw_only=True):
    """Native closure arguments and results ordered by their case-sensitive names."""

    inputs: tuple[SocketItem, ...] = ()
    outputs: tuple[SocketItem, ...] = ()

    @classmethod
    def of(cls, interface: Interface, /) -> "ClosureSignature":
        """Projects a group interface's names, classes, shapes, and keys into a closure contract."""

        def port(socket: Socket) -> SocketItem:
            return SocketItem.of(socket.title, socket.refined, structure_type=socket.structure_type or "AUTO", key=socket.key)

        return cls(inputs=tuple(map(port, interface.socket_items("INPUT"))), outputs=tuple(map(port, interface.socket_items("OUTPUT"))))

    @classmethod
    def indexed(cls, *outputs: SocketItem) -> "ClosureSignature":
        """Declares the Index input supplied by Blender's Closure to List node."""
        return cls(inputs=(SocketItem.of("Index", bpy.types.NodeSocketInt, structure_type="SINGLE"),), outputs=outputs)

    @property
    def content(self) -> ZoneItems:
        """Item declaration shared by definitions and evaluations."""
        return ZoneItems(sections=((ZoneSection.INPUT, self.inputs), (ZoneSection.OUTPUT, self.outputs)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [REGIONS]


def repeat_zone(
    iterations: Term,
    items: tuple[tuple[str, type[bpy.types.NodeSocket], Term], ...],
    body: Callable[[Expr, Mapping[str, Expr]], Mapping[str, Term]],
    /,
    *,
    inspection_index: int = 0,
    key: Option[Key] = NOTHING,
) -> Mapping[str, Expr]:
    """Carries values through Blender's Repeat region."""
    return carry_region(
        (bpy.types.GeometryNodeRepeatInput, bpy.types.GeometryNodeRepeatOutput),
        ZoneSection.REPEAT,
        ((SocketItem.of(name, kind), value) for name, kind, value in items),
        ("Iteration", bpy.types.NodeSocketInt),
        body,
        key,
        initial=(("Iterations", iterations),),
        members={"inspection_index": inspection_index},
    )


def carry_region(
    pair: tuple[type[bpy.types.Node], type[bpy.types.Node]],
    section: ZoneSection,
    state: Iterable[tuple[SocketItem, Term]],
    step: tuple[str, type[bpy.types.NodeSocket]],
    body: Callable[[Expr, Mapping[str, Expr]], Mapping[str, Term]],
    key: Option[Key],
    /,
    *,
    initial: tuple[tuple[str, Term], ...] = (),
    final: tuple[tuple[str, Term], ...] = (),
    members: Members = MappingProxyType({}),
) -> Mapping[str, Expr]:
    """Carry ordered items from a paired entry through a body to its exit."""
    entering, leaving = pair
    operands = tuple(state)
    ports = tuple(item for item, _ in operands)
    entry = region_input(entering, key, *initial, *wire_sockets(section, operands))
    result = body(entry.at(*step), project_sockets(entry, section, ports))
    output = region_output(leaving, entry, key, ZoneItems.of(section, ports), members, *final, *bind_sockets(section, ports, result))
    return project_sockets(output, section, ports)


def closure_zone(signature: ClosureSignature, body: Callable[[Mapping[str, Expr]], Mapping[str, Term]], /, *, define_signature: bool = False, key: Option[Key] = NOTHING) -> Expr:
    """Defines a native closure value from a signature and a body."""
    entry = region_input(bpy.types.NodeClosureInput, key)
    args = project_sockets(entry, ZoneSection.INPUT, signature.inputs)
    return region_output(bpy.types.NodeClosureOutput, entry, key, signature.content, {"define_signature": define_signature}, *bind_sockets(ZoneSection.OUTPUT, signature.outputs, body(args))).at(
        "Closure", bpy.types.NodeSocketClosure
    )


def evaluate_closure(closure: Expr, signature: ClosureSignature, inputs: Mapping[str, Term], /, *, define_signature: bool = False) -> Mapping[str, Expr]:
    """Invokes a closure with the same signature used to define it or describe its asset contract."""
    node = Expr(
        kind=bpy.types.NodeEvaluateClosure,
        inputs=(("Closure", closure), *bind_sockets(ZoneSection.INPUT, signature.inputs, inputs)),
        members={"define_signature": define_signature},
        content=Some(signature.content),
    )
    return project_sockets(node, ZoneSection.OUTPUT, signature.outputs)


def region_input(kind: type[bpy.types.Node], key: Option[Key], /, *inputs: tuple[str, Term]) -> Expr:
    """Declare a region entry under its saved input key."""
    return Expr(kind=kind, inputs=inputs, key=key.map(lambda base: f"{base}_in"))


def region_output(kind: type[bpy.types.Node], entry: Expr, key: Option[Key], items: ZoneItems, members: Members, /, *inputs: tuple[str, Term]) -> Expr:
    """Declare a region exit paired to its entry under the saved output key."""
    return Expr(kind=kind, inputs=inputs, members=members, content=Some(items), key=key.map(lambda base: f"{base}_out"), paired=Some(entry))


# --- [SOCKETS]


def bind_sockets(section: ZoneSection, ports: Iterable[SocketItem], terms: Mapping[str, Term], /) -> tuple[tuple[str, Term], ...]:
    """Bind terms to the native item collection in declaration order."""
    return wire_sockets(section, ((item, terms[item.address]) for item in ports))


def wire_sockets(section: ZoneSection, operands: Iterable[tuple[SocketItem, Term]], /) -> tuple[tuple[str, Term], ...]:
    """Address operands by item within their native collection."""
    return tuple((section.address(item), value) for item, value in operands)


def project_sockets(node: Expr, section: ZoneSection, ports: Iterable[SocketItem], /, *, structure_type: StructureType | None = None) -> Mapping[str, Expr]:
    """Project the declared sockets from a shared node occurrence."""
    return MappingProxyType({item.address: node.at(section.address(item), item.kind, structure_type=item.structure_type if structure_type is None else structure_type) for item in ports})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ClosureSignature", "closure_zone", "evaluate_closure", "repeat_zone"]
