"""Subjects: what a word of the command line names, a picture on disk as it is or a material to draw from its design document, its chain of stages, a row of a match list or a folder of maps."""

from collections.abc import Mapping
from functools import cache, partial
from importlib import resources
from pathlib import Path
from typing import Final

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import OpenImageIO

from rasm.mahak.sets import Map
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

PICTURES: Final = frozenset(f".{suffix}" for held in OpenImageIO.get_string_attribute("extension_list").split(";") for suffix in held.partition(":")[2].split(","))

# --- [TYPES] ----------------------------------------------------------------------------


class Picture(msgspec.Struct, frozen=True, kw_only=True):
    """A picture on disk, graded as it is."""

    name: str
    token: str
    path: Path


class Material(msgspec.Struct, frozen=True, kw_only=True):
    """A material to draw: its stages as a chain with changed values, a design document or a folder of maps, beside the title of the set it is judged against and the meters that set spans."""

    name: str
    token: str = ""
    title: str = ""
    chain: str | tuple[Mapping[str, object] | str, ...] | None = None
    values: Mapping[str, object] = {}
    document: Path | None = None
    maps: Path | None = None
    width: float | None = None


type Subject = Picture | Material

_ROWS: Final = msgspec.json.Decoder(tuple[Material, ...] | Mapping[str, object])
FAMILIES: Final = resources.files(__name__.rpartition(".")[0]).joinpath("subjects")

# --- [OPERATIONS] -----------------------------------------------------------------------


def subjects(token: str, /) -> Outcome[tuple[Subject, ...]]:
    """Decodes one word of the command line into the subjects it names.

    A picture file is one subject and a folder of pictures each of them. A folder whose pictures
    mostly name a kind of map is a set of maps. A JSON file is a list of rows, all of them or the one named after
    `#`, or one design document. A family or a row this product holds names its rows, and any
    other word is a chain of stages.

    Returns:
        Subjects, or the fault of a file that cannot be read or a row no list holds.
    """
    place, _, chosen = token.partition("#")
    path = Path(place)

    def pictured(file: Path, /) -> Picture:
        return Picture(name=f"{file.parent.name}/{file.stem}", token=str(file), path=file)

    def listed(found: tuple[Material, ...] | Mapping[str, object], /) -> Outcome[tuple[Subject, ...]]:
        if isinstance(found, Mapping):
            return Ok((Material(name=f"{path.parent.name}/{path.stem}", token=token, document=path),))
        held = tuple(msgspec.structs.replace(row, name=f"{path.stem}/{row.name}", token=f"{place}#{row.name}") for row in found if chosen in {"", row.name} and row.chain is not None)
        return Ok(held) if held else Error(Fault.of(Reason.ABSENT, path, member=chosen or "row with a chain"))

    match path:
        case folder if folder.is_dir():
            files = sorted(file for file in folder.iterdir() if file.suffix.lower() in PICTURES)
            mapped = 2 * sum(any(word in file.stem.casefold().replace(" ", "") for kind in Map for word in kind.words) for file in files) > len(files)
            return Ok((Material(name=f"{folder.parent.name}/{folder.name}", token=token, maps=folder),) if mapped else tuple(map(pictured, files)))
        case file if file.is_file() and file.suffix.lower() in PICTURES:
            return Ok((pictured(file),))
        case file if file.is_file():
            return catch(Path.read_bytes, exception=OSError)(file).bind(catch(_ROWS.decode, exception=msgspec.DecodeError)).map_error(partial(Fault.of, Reason.UNREADABLE, file)).bind(listed)
        case _:
            rows = tuple(row for family, held in families().items() for row in held if token in {family, row.token})
            return Ok(rows or (Material(name=token, token=token, chain=token),))


@cache
def families() -> Mapping[str, tuple[Material, ...]]:
    """Reads the rows this product holds, one file a family, each row named by its family and its own name."""
    decode = msgspec.json.Decoder(tuple[Material, ...]).decode
    held = {file.name.partition(".")[0]: catch(decode, exception=msgspec.DecodeError)(file.read_bytes()) for file in FAMILIES.iterdir()}
    return {
        family: tuple(msgspec.structs.replace(row, name=f"{family}/{row.name}", token=row.name) for row in rows.ok if row.chain is not None) for family, rows in held.items() if isinstance(rows, Ok)
    }


def every(tokens: tuple[str, ...], /) -> Outcome[tuple[Subject, ...]]:
    """Decodes every word, keeping each refusal."""
    return accumulated(map(subjects, tokens)).map(lambda held: tuple(subject for group in held for subject in group))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Material", "Picture", "Subject", "every", "families", "subjects"]
