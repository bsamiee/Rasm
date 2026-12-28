"""Asset catalogs and the definition file that holds them at the root of a library."""

from collections.abc import Iterable
from functools import partial
from itertools import chain, count
from pathlib import Path
from typing import Annotated, Final, Self
from uuid import NAMESPACE_URL, UUID, uuid5

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import RecordFile

# --- [VALUES] ---------------------------------------------------------------------------

_HEADER: Final = "VERSION 1"
_SIMPLE_NAME: Final = Descriptor.of(bpy.types.AssetMetaData, "catalog_simple_name", bpy.types.StringProperty).prop

# --- [TYPES] ----------------------------------------------------------------------------

type CatalogPath = Annotated[str, msgspec.Meta(pattern=r"\A(?!(?:.*/)?\.(?:/|\Z))[^:/\\\s]+(?:[ /][^:/\\\s]+)*\Z")]


class Catalog(msgspec.Struct, frozen=True, kw_only=True):
    """Place in an asset library's catalog tree, `simple_name` standing for it in files that lost the tree."""

    uuid: UUID
    path: str
    simple_name: str


class CatalogFile(msgspec.Struct, frozen=True, kw_only=True):
    """Catalogs of an asset library, in Blender's `blender_assets.cats.txt` at its root."""

    path: Path
    catalogs: tuple[Catalog, ...] = ()

    @classmethod
    def read(cls, library: Path, /) -> Outcome[Self]:
        """Reads the catalogs of the library at a folder, none for a library without a definition file."""
        path = library / "blender_assets.cats.txt"
        return _record(path).found().bind(lambda text: _parsed(text.default_value(""), path)).map(lambda catalogs: cls(path=path, catalogs=catalogs))

    def find(self, catalog: UUID | str, /) -> Outcome[Catalog]:
        """Returns the catalog with a UUID, or the first at a path."""
        found = next((held for held in self.catalogs if (held.uuid if isinstance(catalog, UUID) else held.path) == catalog), None)
        return option.of_optional(found).to_result_with(lambda: Fault.of(Reason.ABSENT, self.path, member=catalog))

    def add(self, paths: Iterable[CatalogPath], /, *, namespace: str) -> Outcome[Self]:
        """Adds a catalog to the file at each path it lacks, keeping its comments and what others wrote meanwhile. A namespace gives a path the same UUID on every machine."""
        wanted = frozenset(paths)
        if wanted <= {held.path for held in self.catalogs}:
            return Ok(self)

        def extended(text: str) -> Outcome[str]:
            return _parsed(text, self.path).map(lambda held: _appended(text, held, sorted(wanted - {catalog.path for catalog in held}), namespace))

        written = _record(self.path).update(extended, initial="")
        return written.bind(lambda update: _parsed(update.after, self.path)).map(lambda catalogs: msgspec.structs.replace(self, catalogs=catalogs))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _record(path: Path, /) -> RecordFile[str]:
    return RecordFile(path=path, decoder=lambda raw: raw.decode(errors="surrogateescape"), encoder=lambda text: text.encode(errors="surrogateescape"))


def _simple_name(path: str, /) -> str:
    """Names a catalog as Blender does, by the end of its path where the whole is too long."""
    encoded, limit = path.replace("/", "-").encode(), _SIMPLE_NAME.length_max
    return encoded.decode() if len(encoded) < limit else f"...{encoded[4 - limit :].decode(errors='ignore')}"


def _parsed(text: str, path: Path, /) -> Outcome[tuple[Catalog, ...]]:
    refused = partial(Fault.of, Reason.UNREADABLE, path)

    def row(line: str) -> Outcome[Catalog]:
        match line.split(":", 2):
            case (uuid, place, *rest) if place := place.strip().strip("/"):
                return catch(UUID, exception=ValueError)(uuid.strip()).map_error(refused).map(lambda held: Catalog(uuid=held, path=place, simple_name=rest[0].strip() if rest else _simple_name(place)))
            case (_, _, *_):
                return Error(refused(f"empty catalog path in {line!r}"))
            case _:
                return Error(refused(f"malformed catalog line {line!r}"))

    match tuple(stripped for raw in text.splitlines() if (stripped := raw.strip()) and not stripped.startswith("#")):
        case ():
            return Ok(())
        case (header, *rows) if header == _HEADER:
            return accumulated(map(row, rows))
        case (header, *_) if header.startswith("VERSION "):
            return Error(refused(f"unsupported catalog header {header!r}"))
        case _:
            return Error(refused(f"missing {_HEADER} header"))


def _appended(text: str, held: tuple[Catalog, ...], paths: list[str], namespace: str, /) -> str:
    taken = {catalog.uuid for catalog in held}

    def row(path: str) -> str:
        seed = uuid5(NAMESPACE_URL, f"{namespace}/{path}")
        uuid = next(candidate for candidate in chain((seed,), (uuid5(seed, str(index)) for index in count())) if candidate not in taken)
        return f"{uuid}:{path}:{_simple_name(path)}"

    newline = "\r\n" if "\r\n" in text else "\n"
    opening = () if any(line.strip() == _HEADER for line in text.splitlines()) else ("# Blender Asset Catalog Definition File", "", _HEADER, "")
    return newline.join((*((text.removesuffix(newline),) if text else ()), *opening, *map(row, paths), ""))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Catalog", "CatalogFile"]
