"""Subjects: what a word of the command line names, with what draws it and the real thing it stands beside."""

from collections.abc import Mapping
from functools import cache, partial
from importlib import resources
from itertools import starmap
from pathlib import Path
import re
from typing import Annotated, Final

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import OpenImageIO

from rasm.mahak.grading import Kind
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import words

# --- [VALUES] ---------------------------------------------------------------------------

FAMILIES: Final = resources.files(__name__.rpartition(".")[0]).joinpath("subjects")
PICTURES: Final = frozenset(f".{suffix}" for held in OpenImageIO.get_string_attribute("extension_list").split(";") for suffix in held.partition(":")[2].split(","))
FILMS: Final = frozenset({".mov", ".mp4", ".mkv", ".webm", ".avi", ".m4v"})

# --- [TYPES] ----------------------------------------------------------------------------


class Design(msgspec.Struct, frozen=True, kw_only=True):
    """A surface the shaders form, its stages in order as a design document of the material library states them."""

    formed: tuple[Mapping[str, object], ...]
    weathered: tuple[Mapping[str, object], ...] = ()

    @property
    def stages(self) -> tuple[Mapping[str, object], ...]:
        """Every stage in the order it forms the surface."""
        return self.formed + self.weathered


class _Stated(msgspec.Struct, frozen=True):
    size_m: tuple[float, float] | None = None
    width_m: float | None = None
    height_scale_m: float | None = None


class Maps(msgspec.Struct, frozen=True, kw_only=True):
    """A surface a folder of maps holds, with the meters it spans and its relief in meters where stated."""

    folder: Path
    width: float | None = None
    relief: float | None = None

    @classmethod
    def of(cls, folder: Path, width: float | None = None, /) -> "Outcome[Maps]":
        """Reads a folder with what the `source.json` beside its maps states, `width` standing for one it leaves out."""
        stated = folder / "source.json"
        read = catch(Path.read_bytes, exception=OSError)(stated).bind(catch(msgspec.json.Decoder(_Stated).decode, exception=msgspec.DecodeError)) if stated.exists() else Ok(_Stated())

        def spanned(held: _Stated, /) -> "Maps":
            spans = (width, held.width_m, min(held.size_m) if held.size_m is not None else None)
            return cls(folder=folder, width=next((span for span in spans if span is not None), None), relief=held.height_scale_m)

        return read.map(spanned).map_error(partial(Fault.of, Reason.UNREADABLE, stated))

    @property
    def files(self) -> tuple[Path, ...]:
        """Maps of the folder, without the picture that previews them."""
        return tuple(sorted(file for file in self.folder.iterdir() if file.suffix.lower() in PICTURES and "preview" not in words(file.stem.casefold())))

    def named(self, *names: str) -> Path | None:
        """Finds the map whose file name holds one of some words."""
        return next((file for file in self.files if not set(words(file.stem.casefold())).isdisjoint(names)), None)


class Pictures(msgspec.Struct, frozen=True, kw_only=True):
    """A picture on disk, a film in one file, or the frames of a film in the order of their numbers."""

    files: tuple[Path, ...]

    @property
    def film(self) -> bool:
        """Whether the pictures follow each other in time."""
        return len(self.files) > 1 or self.files[0].suffix.lower() in FILMS


type Source = Design | Maps | Pictures


class Subject(msgspec.Struct, frozen=True, kw_only=True):
    """A thing to grade: what draws it, the title of the set or the pictures it stands beside, and the families a stranger may name it by.

    `known` is a grade settled before, which tells how far a judge's scale lies from it.
    """

    name: str
    token: str
    source: Source
    title: str = ""
    width: float | None = None
    known: float | None = None
    families: frozenset[str] = frozenset()

    @property
    def kind(self) -> Kind:
        """What the subject is graded as unless the command says otherwise."""
        return Kind.FILM if isinstance(self.source, Pictures) else Kind.MATERIAL


class Row(msgspec.Struct, frozen=True, kw_only=True):
    """One line of a family: a design, or the set itself where it states none, beside the title of the set it is judged against and what the design cannot show yet."""

    name: str = ""
    title: str = ""
    width: float | None = None
    formed: tuple[Mapping[str, object], ...] = ()
    weathered: tuple[Mapping[str, object], ...] = ()
    known: float | None = None
    missing: str = ""


_ROWS: Final = msgspec.json.Decoder(tuple[Row, ...] | Row)

# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def families() -> Mapping[str, tuple[Row, ...]]:
    """Reads the rows this product holds, one file a family."""
    decode = msgspec.json.Decoder(tuple[Row, ...]).decode
    return {file.name.partition(".")[0]: decode(file.read_bytes()) for file in sorted(FAMILIES.iterdir(), key=str)}


type Substance = Annotated[str, msgspec.Meta(extra_json_schema={"enum": [*(name for name, rows in families().items() if any(row.formed for row in rows)), "none of these"]})]


def related(stages: tuple[Mapping[str, object], ...], title: str = "", /) -> frozenset[str]:
    """Names the families that hold a design of the same first stage or beside the same set, any of which a stranger names a surface by."""
    first = stages[0]["stage"] if stages else None
    formed = {family: tuple(row for row in rows if row.formed) for family, rows in families().items()}
    return frozenset(family for family, rows in formed.items() if any(row.title == title for row in rows) or 2 * sum(row.formed[0]["stage"] == first for row in rows) > len(rows) > 0)


def subjects(token: str, library: Path, /) -> Outcome[tuple[Subject, ...]]:
    """Decodes one word of the command line into the subjects it names.

    A folder with a map of heights or normals is a surface, one of numbered pictures a film, and any
    other each of its pictures. A JSON file or JSON text is a design document or a list of rows, all
    of them or the one named after `#`. A family or a row this product holds names its rows, and
    `stage/preset+stage/preset` a chain of presets.

    Returns:
        Subjects, or the fault of a file that cannot be read or a word that names nothing.
    """
    place, _, chosen = token.partition("#")
    path = Path(place)

    def numbered(file: Path, /) -> tuple[tuple[bool, int, str], ...]:
        return tuple((part.isdigit(), int(part) if part.isdigit() else 0, part) for part in re.split(r"(\d+)", file.name))

    def pictured(files: tuple[Path, ...], /) -> Subject:
        return Subject(name=f"{files[0].parent.name}/{files[0].stem}", token=str(files[0]), source=Pictures(files=files), families=frozenset(families().keys() & {files[0].parent.name}))

    def rowed(family: str, row: Row, /) -> Outcome[Subject]:
        stages = (*row.formed, *row.weathered)
        folder = titles(library).get(row.title)
        source = (
            Ok(Design(formed=row.formed, weathered=row.weathered)) if row.formed else Error(Fault.of(Reason.ABSENT, row.name, member="design or set")) if folder is None else Maps.of(folder, row.width)
        )
        return source.map(
            lambda held: Subject(
                name=f"{family}/{row.name}",
                token=token if path.exists() else row.name,
                source=held,
                title=row.title if row.formed else "",
                width=row.width,
                known=row.known,
                families=related(stages, row.title),
            )
        )

    def listed(held: tuple[Row, ...] | Row, /) -> Outcome[tuple[Subject, ...]]:
        rows = (msgspec.structs.replace(held, name=held.name or path.stem[:80]),) if isinstance(held, Row) else tuple(row for row in held if chosen in {"", row.name})
        return accumulated(rowed(path.parent.name if isinstance(held, Row) else path.stem, row) for row in rows) if rows else Error(Fault.of(Reason.ABSENT, place, member=chosen))

    def decoded(raw: bytes, /) -> Outcome[tuple[Subject, ...]]:
        return catch(_ROWS.decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, place[:80])).bind(listed)

    match path:
        case _ if place.startswith(("{", "[")):
            return decoded(token.encode())
        case _ if path.is_dir():
            files = tuple(sorted((file for file in path.iterdir() if file.suffix.lower() in PICTURES | FILMS), key=numbered))
            sequence = len({re.sub(r"\d+", "", file.name) for file in files}) == 1 < len(files)

            def held(maps: Maps, /) -> tuple[Subject, ...]:
                whole = (Subject(name=f"{path.parent.name}/{path.name}", token=token, source=maps),)
                return whole if maps.named("height", "displacement", "normal") is not None else (pictured(files),) if sequence else tuple(pictured((file,)) for file in files)

            return Maps.of(path).map(held)
        case _ if path.is_file() and path.suffix.lower() in PICTURES | FILMS:
            return Ok((pictured((path,)),))
        case _ if path.is_file():
            return catch(Path.read_bytes, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNREADABLE, path)).bind(decoded)
        case _:
            rows = tuple((family, row) for family, held in families().items() for row in held if token in {family, row.name, f"{family}/{row.name}"} and (row.formed or row.known is not None))
            return accumulated(starmap(rowed, rows)) if rows else chained(token)


def chained(token: str, /) -> Outcome[tuple[Subject, ...]]:
    """Reads a chain of presets, `stage/preset` joined by `+`."""
    parts = tuple(part.strip().partition("/") for part in token.split("+"))
    formed = tuple({"stage": stage, **({"base": base} if base else {})} for stage, _, base in parts)
    named = related(formed)
    return (
        Ok((Subject(name=token, token=token, source=Design(formed=formed), families=named),))
        if all(re.fullmatch(r"\w+", stage) for stage, _, _ in parts)
        else Error(Fault.of(Reason.ABSENT, "mahak", member=token))
    )


@cache
def titles(library: Path, /) -> Mapping[str, Path]:
    """Folders of a library two and three levels down, by name."""
    return {folder.name: folder for level in ("*/*/", "*/*/*/") for folder in library.glob(level)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Design", "Maps", "Pictures", "Row", "Source", "Subject", "Substance", "families", "related", "subjects", "titles"]
