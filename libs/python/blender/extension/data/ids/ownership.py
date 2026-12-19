"""Ownership marks, data-block lifetimes, reuse, replacement, and import merging."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from enum import auto, Enum
from functools import partial
from typing import Final, Self, TypedDict, Unpack

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import idprop
import msgspec
from typing_extensions import TypeForm

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.stores import ContentHash

from ...errors import HostReason
from ..lifecycle.acquisitions import Tier
from ..lifecycle.identity import Identity, Key
from ..lifecycle.registration import Acquisitions, ImportHandler, Resource
from ..rna.descriptors import converted_value, custom_read
from .references import collection_name, renamed, RenameResult

# --- [TYPES] ----------------------------------------------------------------------------


class Saved(Enum):
    """Lifetime of owned data in saved blend file."""

    NEVER = auto()
    USED = auto()
    ALWAYS = auto()


class Origin(TypedDict, total=False):
    """Source, content, and slot telling apart the holders of one row."""

    of: Option[bpy.types.ID]
    content: Option[ContentHash]
    slot: Option[int]


# --- [MODELS] ---------------------------------------------------------------------------


class Mark(msgspec.Struct, frozen=True, kw_only=True):
    """Ownership mark stored on holder."""

    key: Key
    of: Option[bpy.types.ID] = NOTHING
    content: Option[ContentHash] = NOTHING
    slot: Option[int] = NOTHING

    @classmethod
    def read(cls, identity: Identity, holder: bpy.types.ID | bpy.types.Node) -> Option[Self]:
        """Returns validated mark, Nothing for a missing mark or invalid key, absent or invalid other fields read as Nothing."""
        match custom_read(holder, identity.manifest.id):
            case Ok(idprop.types.IDPropertyGroup() as held):
                return mark_field(held, "key", Key).map(
                    lambda key: cls(key=key, of=mark_field(held, "of", bpy.types.ID), content=mark_field(held, "content", ContentHash), slot=mark_field(held, "slot", int))
                )
            case _:
                return NOTHING

    def write(self, identity: Identity, holder: bpy.types.ID | bpy.types.Node) -> Outcome[None]:
        """Writes present fields under manifest ID."""
        fields = {name: held for name, value in msgspec.structs.asdict(self).items() for held in (value.to_list() if isinstance(value, Some | Nothing) else (value,))}
        return catch(holder.__setitem__, exception=TypeError)(identity.manifest.id, fields).map_error(partial(Fault.of, HostReason.REFUSED, identity.manifest.id))


class Ownership[T: bpy.types.ID](msgspec.Struct, frozen=True, kw_only=True):
    """Owned ID kind for one purpose."""

    # --- [STATE]

    kind: type[T]
    key: Key
    saved: Saved
    single: bool = True

    # --- [HOLDERS]

    def held(self, identity: Identity) -> tuple[tuple[T, Mark], ...]:
        """Returns local holders and marks in collection order, linked library blocks staying their library's."""
        return local_held(identity, self.kind, frozenset((self.key,)))

    def marked(self, identity: Identity, holder: bpy.types.ID | bpy.types.Node) -> Option[Mark]:
        """Returns holder's mark, Nothing for another purpose."""
        return Mark.read(identity, holder).filter(lambda mark: mark.key == self.key)

    def found(self, identity: Identity, **origin: Unpack[Origin]) -> Option[T]:
        """Returns earliest holder of origin."""
        wanted = Mark(key=self.key, **origin)
        return option.of_optional(min((block for block, mark in self.held(identity) if mark == wanted), key=lambda block: block.session_uid, default=None))

    def reused(self, identity: Identity, **origin: Unpack[Origin]) -> Option[T]:
        """Returns the holder a single row reuses for origin, Nothing for a row holding many."""
        return self.found(identity, **origin) if self.single else NOTHING

    def serving(self, identity: Identity, source: bpy.types.ID) -> tuple[T, ...]:
        """Returns holders marked for source."""
        return tuple(block for block, mark in self.held(identity) if mark.of == Some(source))

    def owned(self, identity: Identity, block: T, *, filled: Callable[[T], Outcome[T]] = Ok, scope: Option[ExitStack] = NOTHING, **origin: Unpack[Origin]) -> Outcome[T]:
        """Marks and fills new block under `kept_block` rollback."""

        def configured() -> T:
            block.is_runtime_data = self.saved is Saved.NEVER
            block.use_fake_user = self.saved is Saved.ALWAYS
            return block

        return kept_block(Ok(block), lambda block: Mark(key=self.key, **origin).write(identity, block).map(lambda _: configured()).bind(filled), scope)

    def made(self, identity: Identity, build: Callable[[], Outcome[T]], *, filled: Callable[[T], Outcome[T]] = Ok, scope: Option[ExitStack] = NOTHING, **origin: Unpack[Origin]) -> Outcome[T]:
        """Reuses equal-mark holder of single row or owns built block, then fills it."""
        return self.reused(identity, **origin).map(filled).default_with(lambda: build().bind(lambda block: self.owned(identity, block, filled=filled, scope=scope, **origin)))

    def created(self, identity: Identity, new: Callable[[str], T], name: str) -> Outcome[T]:
        """Reuses equal-mark holder of single row or owns the block a collection's `new` creates under name."""
        return self.made(identity, lambda: catch(new, exception=RuntimeError)(name).map_error(partial(Fault.of, HostReason.REFUSED, self.key)))

    def rebuilt(self, identity: Identity, held: T, build: Callable[[], Outcome[T]]) -> Outcome[T]:
        """Replaces marked block with built one under its name, `TAKEN` fault when another block holds the name."""

        def swapped(block: T) -> Outcome[T]:
            name, prior = held.name, block.name

            def swapped_name(status: RenameResult) -> Outcome[T]:
                match status:
                    case "RENAMED_COLLISION_ADJUSTED" | "UNCHANGED_COLLISION":
                        taken = Error(Fault.of(HostReason.TAKEN, name, member=collection_name(type(block))))
                        return renamed(block, prior).bind(lambda _: taken)
                    case _:
                        held.user_remap(block)
                        return released((held,)).map(lambda _: block)

            return renamed(block, name, mode="ALWAYS" if held.library is None else "NEVER").bind(swapped_name)

        return (
            self
            .marked(identity, held)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, held, member=identity.manifest.id))
            .bind(lambda mark: build().bind(lambda block: self.owned(identity, block, of=mark.of, content=mark.content, slot=mark.slot)))
            .bind(swapped)
        )

    def removed(self, identity: Identity) -> Outcome[int]:
        """Removes zero-user holders of `USED` row, returning their count."""
        return released(tuple(block for block, _ in self.held(identity) if block.users == 0)) if self.saved is Saved.USED else Ok(0)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the saved single row's place on its extension's import merge."""
        return (MERGES, (Tier.APP_HANDLERS, Merges.holding(identity, (self.kind, self.key)))) if self.single and self.saved is not Saved.NEVER else ()


# --- [SERVICES] -------------------------------------------------------------------------


class Merges:
    """Saved single rows of one extension, remapping imported duplicates to the earliest local holder."""

    __slots__ = ("rows",)

    def __init__(self) -> None:
        """Holds no row."""
        self.rows: list[tuple[type[bpy.types.ID], Key]] = []

    @classmethod
    @contextmanager
    def opened(cls, identity: Identity) -> Generator[Self]:
        """Holds a new merge with its import handler until scope exit."""
        merges = cls()
        with ImportHandler(handlers=bpy.app.handlers.blend_import_post, body=partial(merges.merged, identity)).held(identity):
            yield merges

    @staticmethod
    @contextmanager
    def holding(identity: Identity, row: tuple[type[bpy.types.ID], Key]) -> Generator[Outcome[None]]:
        """Holds row on the extension's merge until scope exit."""
        merges = MERGES[identity]
        with ExitStack() as stack:
            merges.rows.append(row)
            stack.callback(merges.rows.remove, row)
            yield Ok(None)

    def merged(self, identity: Identity, context: bpy.types.BlendImportContext) -> Outcome[None]:
        """Scans each held kind once, remapping imported duplicates and removing them in one batch."""
        imported = frozenset(item.id for item in context.import_items if item.id is not None and item.id.library is None)
        kinds = {kind: frozenset(key for held, key in self.rows if held is kind) for kind, _ in self.rows}
        duplicates = tuple(
            (block, keeper)
            for kind, keys in kinds.items()
            if any(isinstance(block, kind) for block in imported)
            for local in (local_held(identity, kind, keys),)
            for keepers in ({mark: block for block, mark in sorted(local, key=lambda pair: pair[0].session_uid, reverse=True)},)
            for block, mark in local
            if block in imported and block != (keeper := keepers[mark])
        )
        seq.iter(lambda pair: pair[0].user_remap(pair[1]))(duplicates)
        return released(tuple(block for block, _ in duplicates)).map(lambda _: None)


MERGES: Final = Resource[Merges](made=Merges.opened)

# --- [OPERATIONS] -----------------------------------------------------------------------


def copied_block[T: bpy.types.ID](block: T, /) -> Outcome[T]:
    """Copies a Blender data-block, returning an absent fault when Blender refuses a copy."""
    return option.of_optional(block.copy()).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member=block.copy.__name__))


def retained[T](result: Outcome[T], rollback: ExitStack, scope: Option[ExitStack] = NOTHING) -> Outcome[T]:
    """Moves rollback callbacks into scope on success, dropping them without scope."""

    def committed(value: T) -> T:
        held = rollback.pop_all()
        seq.iter(lambda outer: outer.enter_context(held))(scope.to_list())
        return value

    return result.map(committed)


def kept_block[B: bpy.types.ID, T](made: Outcome[B], fill: Callable[[B], Outcome[T]], scope: Option[ExitStack] = NOTHING) -> Outcome[T]:
    """Fills new data-block, removing it when fill fails or when given scope unwinds."""

    def filled(block: B) -> Outcome[T]:
        with ExitStack() as rollback:
            rollback.callback(bpy.data.batch_remove, ids=(block,))
            return retained(fill(block), rollback, scope)

    return made.bind(filled)


def tracked[T](scope: ExitStack, removed: Callable[[T], object], made: Outcome[T], /) -> Outcome[T]:
    """Holds the removal of a made item on scope, so the scope's unwind takes it back."""

    def registered(item: T) -> T:
        scope.callback(removed, item)
        return item

    return made.map(registered)


def released(blocks: tuple[bpy.types.ID, ...]) -> Outcome[int]:
    """Removes blocks in one `batch_remove`, returning their count."""
    return (catch(bpy.data.batch_remove, exception=RuntimeError)(ids=blocks) if blocks else Ok(None)).map(lambda _: len(blocks)).map_error(partial(Fault.of, HostReason.REFUSED, blocks))


def mark_field[V](held: idprop.types.IDPropertyGroup, name: str, kind: TypeForm[V], /) -> Option[V]:
    """Returns a stored mark field as kind, Nothing for an absent or invalid field."""
    value: object = held.get(name)
    return option.of_optional(value).bind(lambda stored: converted_value(stored, kind, name).to_option())


def local_held[T: bpy.types.ID](identity: Identity, kind: type[T], keys: frozenset[Key]) -> tuple[tuple[T, Mark], ...]:
    """Returns local blocks of kind with their marks under keys, in collection order."""
    return tuple(
        (block, mark)
        for block in getattr(bpy.data, collection_name(kind))
        if isinstance(block, kind) and block.library is None
        for mark in Mark.read(identity, block).filter(lambda mark: mark.key in keys).to_list()
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Mark", "Ownership", "Saved", "copied_block", "kept_block", "released", "retained", "tracked"]
