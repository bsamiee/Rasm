"""Reuse, replacement, and saved lifetime of marked Blender datablocks."""

from collections.abc import Callable
from contextlib import ExitStack
from enum import auto, Enum
from functools import partial
from typing import Protocol, runtime_checkable, TypedDict, Unpack

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import attempt, HostReason
from rasm.datablocks.ids.blocks import kept_block, released, retained
from rasm.datablocks.ids.marks import Key, local_marks, Mark
from rasm.datablocks.ids.references import collection_name, renamed
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.stores import ContentHash

# --- [TYPES] ----------------------------------------------------------------------------


class Saved(Enum):
    """Whether an owned datablock is runtime-only, saved when used, or always saved."""

    NEVER = auto()
    USED = auto()
    ALWAYS = auto()


class Origin(TypedDict, total=False):
    """Source ID, content hash, and slot distinguishing holders of one purpose."""

    of: Option[bpy.types.ID]
    content: Option[ContentHash]
    slot: Option[int]


@runtime_checkable
class MarkedIDs(Protocol):
    """Read-only ownership information for import handlers and ID discovery."""

    @property
    def kind(self) -> type[bpy.types.ID]:
        """Blender data-block type."""
        ...

    @property
    def key(self) -> Key:
        """Purpose recorded in the data-block's mark."""
        ...

    @property
    def saved(self) -> Saved:
        """Persistence of the marked IDs."""
        ...

    @property
    def single(self) -> bool:
        """Merge imported duplicates of a mark."""
        ...

    def held(self, namespace: str, /, *, data: bpy.types.BlendData | None = None) -> tuple[tuple[bpy.types.ID, Mark], ...]:
        """Local data-blocks with this mark."""
        ...


class Ownership[T: bpy.types.ID](msgspec.Struct, frozen=True, kw_only=True):
    """Acquire, replace and retire data-blocks under a stable mark."""

    kind: type[T]
    key: Key
    saved: Saved
    single: bool = True

    def held(self, namespace: str, /, *, data: bpy.types.BlendData | None = None) -> tuple[tuple[T, Mark], ...]:
        """Returns marked local holders in native collection order."""
        return tuple((block, mark) for block, mark in local_marks(bpy.data if data is None else data, namespace, self.kind) if mark.key == self.key)

    def marked(self, namespace: str, holder: bpy.types.ID | bpy.types.Node, /) -> Option[Mark]:
        """Returns the holder's mark for this purpose, including on linked IDs."""
        return Mark.read(namespace, holder).filter(lambda mark: mark.key == self.key)

    def found(self, namespace: str, /, *, data: bpy.types.BlendData | None = None, **origin: Unpack[Origin]) -> Option[T]:
        """Returns the lowest-session-UID local holder with the requested origin."""
        wanted = Mark(key=self.key, **origin)
        return option.of_optional(min((block for block, mark in self.held(namespace, data=data) if mark == wanted), key=lambda block: block.session_uid, default=None))

    def reused(self, namespace: str, /, *, data: bpy.types.BlendData | None = None, **origin: Unpack[Origin]) -> Option[T]:
        """Returns a matching local holder when this policy owns a single holder per origin."""
        return self.found(namespace, data=data, **origin) if self.single else NOTHING

    def serving(self, namespace: str, source: bpy.types.ID, /, *, data: bpy.types.BlendData | None = None) -> tuple[T, ...]:
        """Returns local holders marked for the source in native collection order."""
        origin = Some(source)
        return tuple(block for block, mark in self.held(namespace, data=data) if mark.of == origin)

    def owned(
        self, namespace: str, block: T, /, *, filled: Callable[[T], Outcome[T]] = Ok, scope: Option[ExitStack] = NOTHING, data: bpy.types.BlendData | None = None, **origin: Unpack[Origin]
    ) -> Outcome[T]:
        """Marks and fills a newly acquired ID, releasing it on failure or supplied scope exit."""
        return self._owned(namespace, Ok(block), Mark(key=self.key, **origin), filled, scope, data)

    def _owned(self, namespace: str, made: Outcome[T], mark: Mark, filled: Callable[[T], Outcome[T]], scope: Option[ExitStack], data: bpy.types.BlendData | None, /) -> Outcome[T]:
        def configured(block: T) -> Outcome[T]:
            def keep(_: None) -> Outcome[T]:
                block.is_runtime_data = self.saved is Saved.NEVER
                block.use_fake_user = self.saved is Saved.ALWAYS
                return filled(block)

            return mark.write(namespace, block).bind(keep)

        return kept_block(made, configured, scope, data=data)

    def made(
        self,
        namespace: str,
        build: Callable[[], Outcome[T]],
        /,
        *,
        filled: Callable[[T], Outcome[T]] = Ok,
        scope: Option[ExitStack] = NOTHING,
        data: bpy.types.BlendData | None = None,
        **origin: Unpack[Origin],
    ) -> Outcome[T]:
        """Fills a reusable holder or lazily builds, marks, and fills a new ID."""
        return self.reused(namespace, data=data, **origin).map(filled).default_with(lambda: self._owned(namespace, build(), Mark(key=self.key, **origin), filled, scope, data))

    def created(self, namespace: str, new: Callable[[str], T], name: str, /, *, data: bpy.types.BlendData | None = None) -> Outcome[T]:
        """Reuses a local holder or creates one with the native collection's constructor."""
        return self.made(namespace, lambda: catch(new, exception=RuntimeError)(name).map_error(partial(Fault.of, HostReason.REFUSED, self.key)), data=data)

    def rebuilt(self, namespace: str, held: T, build: Callable[[], Outcome[T]], /, *, data: bpy.types.BlendData | None = None) -> Outcome[T]:
        """Replaces a marked ID under its name and remaps its users before disposing of it."""
        with ExitStack() as rollback:
            name = held.name

            def restore_name() -> None:
                if held.name != name:
                    held.rename(name, mode="ALWAYS")

            rollback.callback(restore_name)

            def swapped(block: T) -> Outcome[T]:
                previous_name = block.name

                def remapped(_: None) -> Outcome[T]:
                    rollback.callback(block.user_remap, held)
                    return released((held,), data=data).map(lambda _: block)

                def renamed_candidate(status: str) -> Outcome[T]:
                    if status in {"RENAMED_COLLISION_ADJUSTED", "UNCHANGED_COLLISION"}:
                        taken = Fault.of(HostReason.TAKEN, name, member=collection_name(type(block)))
                        return retained(renamed(block, previous_name), rollback).bind(lambda _: Error(taken))
                    return attempt(held, held.user_remap, block).bind(remapped)

                return renamed(block, name, mode="ALWAYS" if held.library is None else "NEVER").bind(renamed_candidate)

            staged = self.marked(namespace, held).to_result_with(lambda: Fault.of(Reason.ABSENT, held, member=namespace))
            replacement = staged.bind(lambda mark: self._owned(namespace, build(), mark, Ok, Some(rollback), data)).bind(swapped)
            return retained(replacement, rollback)

    def removed(self, namespace: str, /, *, data: bpy.types.BlendData | None = None) -> Outcome[int]:
        """Releases unused local holders of a used-only policy and returns the count."""
        return released(tuple(block for block, _ in self.held(namespace, data=data) if block.users == 0), data=data) if self.saved is Saved.USED else Ok(0)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MarkedIDs", "Origin", "Ownership", "Saved"]
