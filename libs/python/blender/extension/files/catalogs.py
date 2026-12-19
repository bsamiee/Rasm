"""Blender asset catalog file format and path syntax."""

from collections.abc import Iterable
from functools import partial
from typing import Annotated, Final
from uuid import UUID

from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

type CatalogPath = Annotated[str, msgspec.Meta(pattern=r"\A(?!(?:.*/)?\.(?:/|\Z))[^:/\\\s]+(?:[ /][^:/\\\s]+)*\Z")]

CATALOG_FILENAME: Final = "blender_assets.cats.txt"
CATALOG_VERSION: Final = "VERSION 1"

# --- [MODELS] ---------------------------------------------------------------------------


class CatalogEntry(msgspec.Struct, frozen=True, kw_only=True):
    """Single row of a Blender `blender_assets.cats.txt` catalog definition file."""

    uuid: str
    path: str
    simple_name: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def parse_catalogs(text: str, /, *, subject: object = CATALOG_FILENAME) -> Outcome[tuple[CatalogEntry, ...]]:
    """Parses Blender `VERSION 1` `blender_assets.cats.txt` text using pure stdlib rules, accumulating line faults."""
    lines = tuple(stripped for raw in text.splitlines() if (stripped := raw.strip()) and not stripped.startswith("#"))

    def parse_line(line: str) -> Outcome[CatalogEntry]:
        match line.split(":", 2):
            case (raw_uuid, raw_path, *rest) if normalized_path := raw_path.strip().strip("/"):
                simple = rest[0].strip() if rest else normalized_path.replace("/", "-")
                return (
                    catch(UUID, exception=ValueError)(raw_uuid.strip())
                    .map_error(partial(Fault.of, Reason.UNREADABLE, subject))
                    .map(lambda uid: CatalogEntry(uuid=str(uid), path=normalized_path, simple_name=simple))
                )
            case (_, _, *_):
                return Error(Fault.of(Reason.UNREADABLE, subject, f"empty catalog path in {line!r}"))
            case _:
                return Error(Fault.of(Reason.UNREADABLE, subject, f"malformed catalog line {line!r}"))

    match lines:
        case ():
            return Ok(())
        case (header, *rest) if header == CATALOG_VERSION:
            return accumulated(map(parse_line, rest))
        case (header, *_) if header.startswith("VERSION "):
            return Error(Fault.of(Reason.UNREADABLE, subject, f"unsupported catalog header {header!r}"))
        case _:
            return Error(Fault.of(Reason.UNREADABLE, subject, f"missing {CATALOG_VERSION} header"))


def format_catalogs(entries: Iterable[CatalogEntry], /) -> str:
    """Formats catalog entries as a Blender `VERSION 1` `blender_assets.cats.txt` document."""
    rows = "\n".join(f"{entry.uuid}:{entry.path}:{entry.simple_name}" for entry in entries)
    return f"# Blender Asset Catalog Definition File\n\n{CATALOG_VERSION}\n\n{rows}\n" if rows else f"# Blender Asset Catalog Definition File\n\n{CATALOG_VERSION}\n"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CATALOG_FILENAME", "CatalogEntry", "CatalogPath", "format_catalogs", "parse_catalogs"]
