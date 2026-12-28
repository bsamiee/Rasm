"""What a node holds beyond its properties: another tree, items with their sockets, a curve, a ramp or an image."""

from abc import abstractmethod
from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType
from typing import ClassVar, override, Self, TYPE_CHECKING

import bpy
from expression import Ok, Option, Some
import msgspec.structs

from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.availability import find_struct
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.interfaces.socket_types import StructureType
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.mappings import grouped
from rasm.records.trees import Node, Tree

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

    from rasm.nodes.trees.reconciliation import Reconciliation

# --- [TYPES] ----------------------------------------------------------------------------


type Members = Mapping[str | RnaPath, Value] | Mapping[RnaPath, Value] | Mapping[str, Value]


class Membered(msgspec.Struct, frozen=True, kw_only=True):
    """Record holding RNA members under their paths, an identifier given as its one-step path."""

    members: Members = MappingProxyType({})

    @property
    def paths(self) -> Mapping[RnaPath, Value]:
        """Members by RNA path."""
        return member_paths(self.members)


class SocketMap(msgspec.Struct, frozen=True, kw_only=True):
    """Native socket identifiers by declared address on each side of a node."""

    inputs: Mapping[str, str] = MappingProxyType({})
    outputs: Mapping[str, str] = MappingProxyType({})

    def side(self, *, output: bool) -> Mapping[str, str]:
        """Identifiers of the output or the input side."""
        return self.outputs if output else self.inputs


class NodeContent(msgspec.Struct, frozen=True, kw_only=True):
    """What a node holds beyond its properties and the values of its sockets."""

    @property
    def digest_form(self) -> object:
        """Encodable form that tells this declaration from another."""
        return msgspec.to_builtins(self, enc_hook=str)

    @property
    def node_form(self) -> object:
        """Part of the declaration that makes a node holding it another node, the rest changing that node in place."""
        return self.digest_form

    @property
    def outputs(self) -> Mapping[str | int, tuple[type[bpy.types.NodeSocket], StructureType]]:
        """Type and structure of the outputs this content gives its node, by position and by declared address."""
        return MappingProxyType({})

    @abstractmethod
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        """Whether the live node holds this content."""

    @abstractmethod
    def fill(self, live: bpy.types.Node, edit: "Reconciliation", /) -> Outcome[bool]:
        """Gives a live node this content within an edit of its tree, answering whether it changed."""


class NodeSettings(NodeContent, frozen=True, kw_only=True):
    """Node state written directly and restored if a later edit fails."""

    @abstractmethod
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        """Writes the content, giving new data-blocks to the scope and every restoration to the rollback."""

    def reconcile(self, live: bpy.types.Node, namespace: str, /, *, scope: Option[ExitStack], rollback: ExitStack) -> Outcome[bool]:
        """Applies a changed declaration, preserving content already in place."""

        def change() -> Outcome[bool]:
            for mark in OwnershipTag.read(namespace, live).to_list():
                rollback.callback(mark.write, namespace, live)
            return self.apply(live, namespace, scope, rollback).map(lambda _: True)

        return self.holds(live, namespace).bind(lambda held: Ok(False) if held else change())

    @override
    def fill(self, live: bpy.types.Node, edit: "Reconciliation", /) -> Outcome[bool]:
        return self.reconcile(live, edit.namespace, scope=Some(edit.resources), rollback=edit.rollback)


class ItemSettings(NodeSettings, frozen=True, kw_only=True):
    """Items a node makes sockets of, each reached by its declared address."""

    @abstractmethod
    def sockets(self, live: bpy.types.Node, namespace: str, /) -> SocketMap:
        """Socket identifiers by declared address."""


class EditorSettings(NodeSettings, frozen=True, kw_only=True):
    """Curve or ramp in a native editor, whose later edits by hand stay until its declaration changes."""

    editor: ClassVar[type[BpyStruct]]
    if TYPE_CHECKING:
        closures: ClassVar[Mapping[rna_enums.SocketClosureTypeItems, int]]
        """Point collections each kind of closure socket uses, fewest first."""

    @classmethod
    @abstractmethod
    def read(cls, holder: BpyStruct, closure_type: "rna_enums.SocketClosureTypeItems | None" = None, /) -> Outcome[Self]:
        """Captures what the holder's editor shows, no more of it than a closure socket of the given kind uses."""

    @property
    def closure_type(self) -> "rna_enums.SocketClosureTypeItems":
        """Kind of closure socket that edits this content."""
        return next(kind for kind, count in self.closures.items() if count >= len(self.points))

    @property
    def members(self) -> Mapping[str, Value]:
        """Settings of the editor itself, one at `None` keeping its live value."""
        named = rna_definition(self.editor).properties
        return {name: value for name, value in msgspec.structs.asdict(self).items() if value is not None and name in named}

    @property
    @abstractmethod
    def points(self) -> Mapping[RnaPath, tuple[Mapping[str, Value], ...]]:
        """Members of every point by the path of its collection."""

    @property
    def tree(self) -> Tree[Value, RnaPath, RnaPath]:
        """Editor values under their owners, each point collection as long as its declaration."""
        points = self.points
        held = grouped((path[:-1], path) for path in points)
        indexed = {path: tuple((*path, index) for index in range(len(rows))) for path, rows in points.items()}
        children = {**held, **indexed, (): (*held.get((), ()), *filter(None, held))}
        members = {(): self.members, **{(*path, index): point for path, held in points.items() for index, point in enumerate(held)}}
        rows = {key: tuple(((name,), value) for name, value in held.items()) for key, held in members.items()}
        return Tree(roots=((),), rows=tuple((key, Node(rows=rows.get(key, ()), children=children.get(key, ()))) for key in dict.fromkeys((*children, *rows))))

    @property
    def stamp(self) -> ContentHash:
        """Hash of the declaration last written."""
        return content_hash(type(self), self)

    def drawn(self, holder: Callable[[], Outcome[BpyStruct]], rollback: ExitStack, /) -> Outcome[bool]:
        """Writes the declaration into the holder's editor and evaluates its owner again, answering whether anything changed. A rollback resolves the holder anew."""

        def shown() -> Outcome[BpyStruct]:
            return holder().bind(lambda live: find_struct(live, self.editor))

        def replaced(editor: BpyStruct, prior: Snapshot) -> Outcome[bool]:
            rollback.callback(lambda: shown().bind(lambda live: prior.apply(live).outcome))
            report, owner = msgspec.structs.replace(prior, tree=self.tree).apply(editor), editor.id_data
            if report.written and owner is not None:
                owner.update_tag()
            return report.required(editor).map(lambda _: bool(report.written))

        return shown().bind(lambda editor: Snapshot.capture(editor, inactive=True).bind(partial(replaced, editor)))

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        return Ok(OwnershipTag.read(namespace, live).bind(lambda mark: mark.content) == Some(self.stamp))

    @override
    def apply(self, live: bpy.types.Node, namespace: str, _scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        return self.drawn(partial(Ok, live), rollback).bind(lambda _: stamped_mark(namespace, live, Some(self.stamp)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def member_paths(members: Members) -> Mapping[RnaPath, Value]:
    """Returns members by RNA path, an identifier as its one-step path."""
    return MappingProxyType({(key,) if isinstance(key, str) else key: value for key, value in members.items()})


def stamped_mark(namespace: str, live: bpy.types.Node, content: Option[ContentHash]) -> Outcome[None]:
    """Updates the declaration stamp on an owned node."""
    return (
        OwnershipTag
        .read(namespace, live)
        .to_result_with(partial(Fault.of, Reason.ABSENT, live, member=namespace))
        .bind(lambda mark: msgspec.structs.replace(mark, content=content).write(namespace, live))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ItemSettings", "Members", "NodeContent", "NodeSettings", "SocketMap", "member_paths"]
