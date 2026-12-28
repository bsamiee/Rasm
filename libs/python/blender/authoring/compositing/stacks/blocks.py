"""Masks and movie clips a layer shows, as blend files another one takes them from."""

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
from rasm.datablocks.ids.references import collection_name, IdName
from rasm.datablocks.rna.structs import bpy_type
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.records.faults import accumulated, Outcome, present
from rasm.records.files import read_bytes
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.transactions import commit, remove_on_exit, unwrap
from rasm.render.dependencies import content_fingerprint

# --- [VALUES] ---------------------------------------------------------------------------

_ORIGIN: Final = RecordProperty(name="packed_from", decoder=msgspec.msgpack.Decoder(bytes))

# --- [TYPES] ----------------------------------------------------------------------------


class PackedBlock(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """A data-block whole, its keyframes and all it refers to with it, as a blend file that holds nothing else.

    `block` names it where it comes from, `kind` is its type, and `content` the hash of what it holds, `None` where a file it reads is not there. A movie stays where it lies.
    """

    block: IdName
    kind: str
    data: bytes
    content: ContentHash | None

    @classmethod
    def of(cls, block: bpy.types.ID, /) -> Outcome[Self]:
        """Writes a data-block to a file of its own, a linked one as a copy that needs its library no more."""

        def filed(content: Option[ContentHash], held: bpy.types.ID) -> Outcome[Self]:
            with TemporaryDirectory(dir=bpy.app.tempdir) as folder:
                path = Path(folder, "block.blend")
                wrote = bpy_call(block, lambda: bpy.data.libraries.write(str(path), {held}, path_remap="ABSOLUTE", compress=True))
                return wrote.bind(lambda _: read_bytes(path)).map(lambda data: cls(block=IdName.of(block), kind=type(block).__name__, data=data, content=content.to_optional()))

        with ExitStack() as scope:
            local = Ok(block) if block.library is None else remove_on_exit(scope, lambda copy: unwrap(remove_ids((copy,))), copy_id(block))
            return content_fingerprint(block).bind(lambda content: local.bind(partial(filed, content)))

    @cached_property
    def identity(self) -> ContentHash:
        """Hash of the file."""
        return content_hash(PackedBlock, self.data)

    def found(self) -> Outcome[bpy.types.ID | None]:
        """Returns the data-block of the open file that came from this one, as somebody left it since, else one that holds the same, `None` where there is neither."""

        def alike(blocks: tuple[bpy.types.ID, ...]) -> Outcome[bpy.types.ID | None]:
            if self.content is None:
                return Ok(None)
            return content_fingerprint(blocks).map(lambda hashes: next((block for block, held in zip(blocks, hashes, strict=True) if held.to_optional() == self.content), None))

        def searched(kind: type[bpy.types.ID]) -> Outcome[bpy.types.ID | None]:
            blocks = tuple(block for block in getattr(bpy.data, collection_name(kind)) if block.library is None)
            origins = accumulated(map(_ORIGIN.read, blocks))
            marked = origins.map(lambda held: next((block for block, origin in zip(blocks, held, strict=True) if origin.to_optional() == self.identity), None))
            return marked.bind(lambda block: alike(blocks) if block is None else Ok(block))

        return bpy_type(bpy.types.ID, self.kind).bind(searched)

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
                block = made.bind(lambda held: present(self.kind, self.block.name, next(iter(held), None)))
                return commit(block.bind(lambda held: _ORIGIN.write(held, self.identity).map(lambda _: held)), rollback, scope)

        return self.found().bind(lambda held: Ok(held) if held is not None else bpy_type(bpy.types.ID, self.kind).bind(appended))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PackedBlock"]
