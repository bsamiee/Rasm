"""Blender asset catalog file format and path syntax."""

from collections.abc import Iterable
from functools import partial
from itertools import chain, count
from pathlib import Path
from typing import Annotated, Final
from uuid import NAMESPACE_URL, UUID, uuid5

from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

CATALOG_FILENAME: Final = "blender_assets.cats.txt"
CATALOG_VERSION: Final = "VERSION 1"

# --- [TYPES] ----------------------------------------------------------------------------

type CatalogPath = Annotated[str, msgspec.Meta(pattern=r"\A(?!(?:.*/)?\.(?:/|\Z))[^:/\\\s]+(?:[ /][^:/\\\s]+)*\Z")]


class CatalogEntry(msgspec.Struct, frozen=True, kw_only=True):
    """Single row of a Blender `blender_assets.cats.txt` catalog definition file."""

    uuid: UUID
    path: str
    simple_name: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def catalog_name(path: str, /, limit: int = 0) -> str:
    name = path.replace("/", "-")
    if not limit or len(encoded := name.encode()) < limit:
        return name
    prefix = "..."[: limit - 1]
    tail = encoded[len(prefix) + 1 - limit :].decode(errors="ignore") if limit > len(prefix) + 1 else ""
    return prefix + tail


def read_catalogs(path: Path, /) -> Outcome[tuple[Option[str], tuple[CatalogEntry, ...]]]:
    """Reads a catalog definition and keeps its original text for rollback."""
    try:
        text = path.read_text(encoding="utf-8", newline="")
        return parse_catalogs(text, subject=path).map(lambda rows: (Some(text), rows))
    except FileNotFoundError:
        return Ok((NOTHING, ()))
    except (OSError, UnicodeError) as error:
        return Error(Fault.of(Reason.UNREADABLE, path, error))


def parse_catalogs(text: str, /, *, subject: object = CATALOG_FILENAME) -> Outcome[tuple[CatalogEntry, ...]]:
    """Parses Blender `VERSION 1` `blender_assets.cats.txt` text using pure stdlib rules, accumulating line faults."""
    lines = tuple(stripped for raw in text.splitlines() if (stripped := raw.strip()) and not stripped.startswith("#"))

    def parse_line(line: str) -> Outcome[CatalogEntry]:
        match line.split(":", 2):
            case (raw_uuid, raw_path, *rest) if normalized_path := raw_path.strip().strip("/"):
                simple = rest[0].strip() if rest else catalog_name(normalized_path)
                return (
                    catch(UUID, exception=ValueError)(raw_uuid.strip())
                    .map_error(partial(Fault.of, Reason.UNREADABLE, subject))
                    .map(lambda uid: CatalogEntry(uuid=uid, path=normalized_path, simple_name=simple))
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


def indexed_catalogs(
    existing: tuple[CatalogEntry, ...], paths: Iterable[CatalogPath], namespace: str, name_limit: int, /, *, selected: UUID | None = None, subject: object = CATALOG_FILENAME
) -> Outcome[tuple[dict[str, UUID], tuple[CatalogEntry, ...]]]:
    """Reuses a selected native UUID or extends the path index with newly named catalogs."""
    if selected is not None:
        return Ok((dict.fromkeys(paths, selected), ())) if any(row.uuid == selected for row in existing) else Error(Fault.of(Reason.ABSENT, subject, member=selected))

    held = {row.path: row.uuid for row in reversed(existing)}
    occupied = {row.uuid for row in existing}

    def available(path: str) -> UUID:
        seed = uuid5(NAMESPACE_URL, f"{namespace}/{path}")
        candidates = chain((seed,), (uuid5(seed, str(index)) for index in count()))
        return next(candidate for candidate in candidates if candidate not in occupied)

    added = tuple(CatalogEntry(uuid=available(path), path=path, simple_name=catalog_name(path, name_limit)) for path in sorted(set(paths) - held.keys()))
    return Ok((held | {row.path: row.uuid for row in added}, added))


def format_catalogs(entries: Iterable[CatalogEntry], /, *, prior: str | None = None) -> str:
    """Formats a new Blender catalog definition or appends rows to its existing text."""
    rows = tuple(f"{entry.uuid}:{entry.path}:{entry.simple_name}" for entry in entries)
    if prior is not None:
        newline = "\r\n" if "\r\n" in prior else "\n"
        header = () if any(line.strip() == CATALOG_VERSION for line in prior.splitlines()) else (CATALOG_VERSION, "")
        prefix = (prior.removesuffix(newline),) if prior else ()
        return newline.join((*prefix, *header, *rows, "")) if rows else prior
    return "\n".join(("# Blender Asset Catalog Definition File", "", CATALOG_VERSION, *(("", *rows) if rows else ()), ""))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CatalogEntry", "CatalogPath", "format_catalogs", "parse_catalogs", "read_catalogs"]
