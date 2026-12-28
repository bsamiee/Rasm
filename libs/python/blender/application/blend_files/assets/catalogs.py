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
from rasm.records.files import atomic_write, remove_file

# --- [VALUES] ---------------------------------------------------------------------------

_HEADER: Final = "VERSION 1"
_SIMPLE_NAME: Final = Descriptor.of(bpy.types.AssetMetaData, ("catalog_simple_name",), bpy.types.StringProperty).prop

# --- [TYPES] ----------------------------------------------------------------------------

type CatalogPath = Annotated[str, msgspec.Meta(pattern=r"\A(?!(?:.*/)?\.(?:/|\Z))[^:/\\\s]+(?:[ /][^:/\\\s]+)*\Z")]


class Catalog(msgspec.Struct, frozen=True, kw_only=True):
    """Place in an asset library's catalog tree, `simple_name` standing for it in files that lost the tree."""

    uuid: UUID
    path: str
    simple_name: str


class CatalogFile(msgspec.Struct, frozen=True, kw_only=True):
    """Blender's `blender_assets.cats.txt`, comments and unknown layout kept. `text` is `None` while the library has none."""

    path: Path
    catalogs: tuple[Catalog, ...] = ()
    text: str | None = None

    @classmethod
    def read(cls, library: Path, /) -> Outcome[Self]:
        """Reads the catalogs of the library at a folder, none for a library without a definition file."""
        path = library / "blender_assets.cats.txt"
        try:
            text = path.read_text(encoding="utf-8", newline="")
        except FileNotFoundError:
            return Ok(cls(path=path))
        except (OSError, UnicodeError) as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))
        return _parsed(text, path).map(lambda catalogs: cls(path=path, catalogs=catalogs, text=text))

    def find(self, catalog: UUID | str, /) -> Outcome[Catalog]:
        """Returns the catalog with a UUID, or the first at a path."""
        found = next((held for held in self.catalogs if (held.uuid if isinstance(catalog, UUID) else held.path) == catalog), None)
        return option.of_optional(found).to_result_with(lambda: Fault.of(Reason.ABSENT, self.path, member=catalog))

    def extended(self, paths: Iterable[CatalogPath], /, *, namespace: str) -> "CatalogFile":
        """Adds a catalog at each path the file lacks. A namespace gives a path the same UUID on every machine."""
        taken = {held.uuid for held in self.catalogs}

        def created(path: str) -> Catalog:
            seed = uuid5(NAMESPACE_URL, f"{namespace}/{path}")
            candidates = chain((seed,), (uuid5(seed, str(index)) for index in count()))
            return Catalog(uuid=next(candidate for candidate in candidates if candidate not in taken), path=path, simple_name=_simple_name(path, _SIMPLE_NAME.length_max))

        added = tuple(map(created, sorted(set(paths) - {held.path for held in self.catalogs})))
        return msgspec.structs.replace(self, catalogs=(*self.catalogs, *added), text=_appended(self.text, added)) if added else self

    def write(self) -> Outcome[Path]:
        """Writes the file whole, or removes it while `text` is `None`."""
        return remove_file(self.path) if self.text is None else atomic_write(self.path, self.text.encode())


# --- [OPERATIONS] -----------------------------------------------------------------------


def _simple_name(path: str, limit: int = 0, /) -> str:
    name = path.replace("/", "-")
    if not limit or len(encoded := name.encode()) < limit:
        return name
    prefix = "..."[: limit - 1]
    tail = encoded[len(prefix) + 1 - limit :].decode(errors="ignore") if limit > len(prefix) + 1 else ""
    return prefix + tail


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


def _appended(text: str | None, added: tuple[Catalog, ...], /) -> str:
    rows = tuple(f"{held.uuid}:{held.path}:{held.simple_name}" for held in added)
    if text is None:
        return "\n".join(("# Blender Asset Catalog Definition File", "", _HEADER, "", *rows, ""))
    newline = "\r\n" if "\r\n" in text else "\n"
    header = () if any(line.strip() == _HEADER for line in text.splitlines()) else (_HEADER, "")
    return newline.join((*((text.removesuffix(newline),) if text else ()), *header, *rows, ""))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Catalog", "CatalogFile"]
