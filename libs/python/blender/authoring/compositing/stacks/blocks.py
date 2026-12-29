"""Masks, movie clips and fonts a layer uses, as blend files another one takes them from."""

from contextlib import ExitStack
from functools import cached_property, partial
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Final, Self

import bpy
from expression import Ok, Option
import msgspec

from rasm.blend_files.libraries import LibraryFile
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import copy_id, remove_ids
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.ids.references import collection_name, IdName
from rasm.datablocks.rna.structs import bpy_type
from rasm.records.faults import Outcome, present
from rasm.records.files import read_with
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import reachable
from rasm.records.structs import Case
from rasm.records.transactions import commit, remove_on_exit, unwrap
from rasm.render.dependencies import content_fingerprint

# --- [VALUES] ---------------------------------------------------------------------------

_ORIGIN: Final = "packed_from"

# --- [TYPES] ----------------------------------------------------------------------------


class PackedBlock(Case, frozen=True, dict=True, forbid_unknown_fields=True):
    """A data-block whole, its keyframes and all it refers to with it, as a blend file that holds nothing else.

    `content` is absent where Blender cannot tell all it holds, as for a mask with keyed shapes. `origin` identifies the original even after edits. A movie stays where it lies.
    """

    block: IdName
    id_type: str
    data: bytes
    content: ContentHash | None
    origin: ContentHash | None = None

    @classmethod
    def of(cls, block: bpy.types.ID, /) -> Outcome[Self]:
        """Writes a data-block to a file of its own, a linked one as a copy that needs its library no more."""

        def filed(content: Option[ContentHash], held: bpy.types.ID) -> Outcome[Self]:
            with TemporaryDirectory(dir=bpy.app.tempdir) as folder:
                path = Path(folder, "block.blend")
                wrote = bpy_call(block, lambda: bpy.data.libraries.write(str(path), {held}, path_remap="ABSOLUTE", compress=True))
                return wrote.bind(lambda _: read_with(Path.read_bytes, path)).map(lambda data: cls(block=IdName.of(block), id_type=type(block).__name__, data=data, content=content.to_optional()))

        def packed(held: bpy.types.ID) -> Outcome[bpy.types.ID]:
            if isinstance(held, bpy.types.VectorFont) and held.packed_file is None and not held.is_property_readonly("filepath"):
                return bpy_call(held, held.pack).map(lambda _: held)
            return Ok(held)

        with ExitStack() as scope:
            copy = block.library is not None or isinstance(block, bpy.types.VectorFont)
            local = remove_on_exit(scope, lambda held: unwrap(remove_ids((held,))), copy_id(block)) if copy else Ok(block)
            saved = content_fingerprint(block).bind(lambda content: local.bind(packed).bind(partial(filed, content)))
        return saved.bind(lambda result: cls._marked(result, block) if result.content is None else Ok(result))

    @cached_property
    def identity(self) -> ContentHash:
        """Hash of the file."""
        return content_hash(PackedBlock, self.data)

    def _marked(self, block: bpy.types.ID) -> Outcome[Self]:
        """Reuses a mark across saves, giving a copy that inherited it a mark of its own."""
        marks = {held: tag.content for held, tag in OwnershipTag.local(bpy.data, _ORIGIN, type(block))}
        origin = marks.get(block)
        if origin is not None and next(held for held, mark in marks.items() if mark == origin) == block:
            return Ok(msgspec.structs.replace(self, origin=origin))
        return self._mark(block).map(lambda _: msgspec.structs.replace(self, origin=self.identity))

    def _mark(self, block: bpy.types.ID) -> Outcome[bpy.types.ID]:
        return OwnershipTag(key=_ORIGIN, content=self.origin or self.identity).write(_ORIGIN, block).map(lambda _: block)

    def found(self, *, compare: bool = True) -> Outcome[bpy.types.ID | None]:
        """Returns the data-block of the open file that came from this one, as somebody left it since, else one that holds the same when comparing contents, `None` where there is neither."""

        def alike(blocks: tuple[bpy.types.ID, ...]) -> Outcome[bpy.types.ID | None]:
            if self.content is None:
                return Ok(None)
            return content_fingerprint(blocks).map(lambda hashes: next((block for block, held in zip(blocks, hashes, strict=True) if held.to_optional() == self.content), None))

        def searched(kind: type[bpy.types.ID]) -> Outcome[bpy.types.ID | None]:
            origins = {self.identity, self.origin} - {None}
            marked = (block for block, tag in OwnershipTag.local(bpy.data, _ORIGIN, kind) if tag.content in origins)
            found = min(marked, key=lambda block: IdName.of(block) != self.block, default=None)
            return Ok(found) if found is not None or not compare else alike(tuple(block for block in getattr(bpy.data, collection_name(kind)) if block.library is None))

        return bpy_type(bpy.types.ID, self.id_type).bind(searched)

    def placed(self, *, scope: ExitStack | None = None) -> Outcome[bpy.types.ID]:
        """Returns the data-block `found` does, else a new one with all it refers to, which the scope removes."""

        def appended(kind: type[bpy.types.ID]) -> Outcome[bpy.types.ID]:
            before = frozenset(block.session_uid for block in bpy.data.all_ids)
            with TemporaryDirectory(dir=bpy.app.tempdir) as folder, ExitStack() as rollback:
                path = Path(folder, "block.blend")
                written = bpy_call(self.block.name, path.write_bytes, self.data)
                file = LibraryFile(path)
                made = written.bind(lambda _: file.contents()).bind(lambda held: file.append({kind: held.names(kind)[:1]}, recursive=True))
                added = frozenset(block.session_uid for block in bpy.data.all_ids) - before
                rollback.callback(lambda: unwrap(remove_ids(tuple(block for block in bpy.data.all_ids if block.session_uid in added))))
                linked = {library for block in bpy.data.all_ids if (library := block.library) is not None}
                used = reachable(linked, lambda library: (parent for parent in (library.parent, library.archive_parent_library) if parent is not None))
                empty = tuple(library for library in bpy.data.libraries if library.session_uid in added and library not in used)
                block = made.bind(lambda held: present(self.id_type, self.block.name, next(iter(held), None)))
                return commit(block.bind(self._mark).bind(lambda held: remove_ids(empty).map(lambda _: held)), rollback, scope)

        return self.found().bind(lambda held: Ok(held) if held is not None else bpy_type(bpy.types.ID, self.id_type).bind(appended))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PackedBlock"]
