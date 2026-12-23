"""Content contracts and rollback for edited native nodes."""

from abc import abstractmethod
from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from typing import override, Self

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec.structs

from rasm.datablocks.ids.marks import Mark
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.stores import content_hash, ContentHash

# --- [TYPES] ----------------------------------------------------------------------------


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
    def write(self, live: bpy.types.Node, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        """Writes live content, assigning any new data-blocks to the supplied scope."""

    def reconcile(self, live: bpy.types.Node, namespace: str, /, *, scope: Option[ExitStack], rollback: ExitStack) -> Outcome[bool]:
        """Applies a changed declaration, preserving content already in place."""

        def change() -> Outcome[bool]:
            for mark in Mark.read(namespace, live).to_list():
                rollback.callback(mark.write, namespace, live)
            return self.apply(live, namespace, scope, rollback).map(lambda _: True)

        return self.holds(live, namespace).bind(lambda held: Ok(False) if held else change())

    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], _rollback: ExitStack, /) -> Outcome[None]:
        """Writes settings and registers any state that needs restoring on failure."""
        return self.write(live, namespace, scope=scope)


class ItemContent(NodeSettings, frozen=True, kw_only=True):
    """Content with semantic addresses for native sockets."""

    @abstractmethod
    def sockets(self, live: bpy.types.Node, namespace: str, /) -> Mapping[str, str]:
        """Socket identifiers by semantic address."""

    def directed_sockets(self, live: bpy.types.Node, namespace: str, /) -> Mapping[bool, Mapping[str, str]]:
        """Socket identifiers by declaration address, separated by native direction."""
        shared = self.sockets(live, namespace)
        return {False: shared, True: shared}


class Edited(NodeSettings, frozen=True, kw_only=True):
    """Content that preserves subsequent editor changes until its declaration changes."""

    @classmethod
    @abstractmethod
    def read(cls, live: bpy.types.Node, /) -> Outcome[Self]:
        """Captures the editor's native content."""

    @abstractmethod
    def applied_to(self, live: bpy.types.Node, /) -> Outcome[None]:
        """Applies the declaration to the native editor."""

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        return Ok(Mark.read(namespace, live).bind(lambda mark: mark.content) == Some(content_hash(type(self), self)))

    @override
    def write(self, live: bpy.types.Node, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        return self.applied_to(live).bind(lambda _: stamped_mark(namespace, live, Some(content_hash(type(self), self))))

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        def restore(prior: Self) -> Outcome[None]:
            rollback.callback(prior.applied_to, live)
            return self.write(live, namespace, scope=scope)

        return self.read(live).bind(restore)


# --- [OPERATIONS] -----------------------------------------------------------------------


def stamped_mark(namespace: str, live: bpy.types.Node, content: Option[ContentHash]) -> Outcome[None]:
    """Updates the declaration stamp on an owned node."""
    return Mark.read(namespace, live).to_result_with(partial(Fault.of, Reason.ABSENT, live, member=namespace)).bind(lambda mark: msgspec.structs.replace(mark, content=content).write(namespace, live))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Content", "Edited", "ItemContent", "NodeSettings"]
