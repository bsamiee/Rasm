"""Content of native nodes beyond their members, and the sockets it adds."""

from abc import abstractmethod
from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType
from typing import ClassVar, override, TYPE_CHECKING

import bpy
from expression import Ok, Option, option, Some
import msgspec.structs

from rasm.datablocks.ids.marks import Mark
from rasm.datablocks.rna.paths import rna_definition, RnaPath, Struct, target_type
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.assignments import Applied
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.stores import content_hash, ContentHash
from rasm.records.trees import Owner, Tree

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class SocketMap(msgspec.Struct, frozen=True, kw_only=True):
    """Native socket identifiers by declared address on each side of a node."""

    inputs: Mapping[str, str] = MappingProxyType({})
    outputs: Mapping[str, str] = MappingProxyType({})

    def side(self, *, output: bool) -> Mapping[str, str]:
        """Identifiers of the output or the input side."""
        return self.outputs if output else self.inputs


class Content(msgspec.Struct, frozen=True, kw_only=True):
    """Native node content whose state extends beyond member assignments."""

    @property
    def digest_form(self) -> object:
        """Builtin form included in expression namespace."""
        return msgspec.to_builtins(self, enc_hook=str)

    @abstractmethod
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        """Whether the live node holds this content."""


class NodeSettings(Content, frozen=True, kw_only=True):
    """Node state written directly and restored if a later edit fails."""

    @abstractmethod
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        """Writes the content, giving new data-blocks to the scope and every restoration to the rollback."""

    def reconcile(self, live: bpy.types.Node, namespace: str, /, *, scope: Option[ExitStack], rollback: ExitStack) -> Outcome[bool]:
        """Applies a changed declaration, preserving content already in place."""

        def change() -> Outcome[bool]:
            for mark in Mark.read(namespace, live).to_list():
                rollback.callback(mark.write, namespace, live)
            return self.apply(live, namespace, scope, rollback).map(lambda _: True)

        return self.holds(live, namespace).bind(lambda held: Ok(False) if held else change())


class ItemContent(NodeSettings, frozen=True, kw_only=True):
    """Content with declared addresses for native sockets."""

    @abstractmethod
    def sockets(self, live: bpy.types.Node, namespace: str, /) -> SocketMap:
        """Socket identifiers by declared address."""


class Edited(NodeSettings, frozen=True, kw_only=True):
    """Curve or ramp in a native editor, whose later edits by hand stay until its declaration changes."""

    editor: ClassVar[type[Struct]]

    @property
    @abstractmethod
    def closure_type(self) -> "rna_enums.SocketClosureTypeItems":
        """Value a closure socket holds to edit this content."""

    @property
    @abstractmethod
    def members(self) -> Mapping[str, Value]:
        """Settings of the editor itself."""

    @property
    @abstractmethod
    def points(self) -> Mapping[RnaPath, tuple[Mapping[str, Value], ...]]:
        """Members of every point by the path of its collection."""

    @property
    def tree(self) -> Tree[Value, RnaPath, RnaPath]:
        """Editor values under their owners, each point collection as long as its declaration."""

        def owner(members: Mapping[str, Value] = MappingProxyType({}), children: Iterable[RnaPath] = ()) -> Owner[Value, RnaPath, RnaPath]:
            return Owner(rows=tuple(((name,), value) for name, value in members.items()), children=tuple(children))

        points = self.points
        parents = dict.fromkeys(path[:-1] for path in points if path[:-1])
        rows = {
            (): owner(self.members, (*(path for path in points if not path[:-1]), *parents)),
            **{parent: owner(children=(path for path in points if path[:-1] == parent)) for parent in parents},
            **{path: owner(children=((*path, index) for index in range(len(held)))) for path, held in points.items()},
            **{(*path, index): owner(point) for path, held in points.items() for index, point in enumerate(held)},
        }
        return Tree(roots=((),), rows=tuple(rows.items()))

    @classmethod
    def held(cls, holder: Struct, /) -> Outcome[Struct]:
        """Finds the editor a node, socket, texture or setting points at, or the editor itself."""
        pointers = (
            getattr(holder, prop.identifier)
            for prop in rna_definition(holder).properties
            if isinstance(prop, bpy.types.PointerProperty) and (kind := target_type(prop)) is not None and issubclass(kind, cls.editor)
        )
        return option.of_optional(holder if isinstance(holder, cls.editor) else next(pointers, None)).to_result_with(partial(Fault.of, Reason.ABSENT, holder, member=cls.editor))

    def drawn(self, holder: Struct, rollback: ExitStack, /) -> Outcome[None]:
        """Writes the declaration into the holder's editor and evaluates its owner again."""

        def replaced(editor: Struct, prior: Snapshot) -> Outcome[None]:
            rollback.callback(_written, prior, editor)
            return _written(Snapshot(struct=prior.struct, tree=self.tree), editor).map(lambda _: holder.id_data.update_tag())

        return self.held(holder).bind(lambda editor: Snapshot.capture(editor, inactive=True).bind(partial(replaced, editor)))

    @property
    def stamp(self) -> ContentHash:
        """Hash of the declaration last written."""
        return content_hash(type(self), self)

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        return Ok(Mark.read(namespace, live).bind(lambda mark: mark.content) == Some(self.stamp))

    @override
    def apply(self, live: bpy.types.Node, namespace: str, _scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        return self.drawn(live, rollback).bind(lambda _: stamped_mark(namespace, live, Some(self.stamp)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _written(snapshot: Snapshot, editor: Struct, /) -> Outcome[None]:
    """Writes a snapshot, its second pass setting members whose native limits the first one moved."""
    report = Applied.join((snapshot.apply(editor), snapshot.apply(editor)))
    return report.outcome.filter_with(lambda _: not report.skipped, lambda _: Fault.of(Reason.ABSENT, editor, member=report.skipped))


def stamped_mark(namespace: str, live: bpy.types.Node, content: Option[ContentHash]) -> Outcome[None]:
    """Updates the declaration stamp on an owned node."""
    return Mark.read(namespace, live).to_result_with(partial(Fault.of, Reason.ABSENT, live, member=namespace)).bind(lambda mark: msgspec.structs.replace(mark, content=content).write(namespace, live))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Content", "Edited", "ItemContent", "NodeSettings", "SocketMap"]
