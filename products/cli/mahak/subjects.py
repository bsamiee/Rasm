"""Subjects: what a word of the command line names, with what draws it and the real thing it stands beside."""

from collections.abc import Mapping
from functools import cache, cached_property, partial
from importlib import resources
from itertools import starmap
from pathlib import Path
import re
from typing import Final

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import OpenImageIO

from rasm.mahak.evidence import Anchor, Capture, Pictures, Provenance, Route
from rasm.mahak.rubric.media import Medium
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Positive
from rasm.records.files import RecordFile
from rasm.records.names import words
from rasm.textures.materials.channels import map_kind, MapKind

# --- [VALUES] ---------------------------------------------------------------------------

FAMILIES: Final = resources.files(__name__.rpartition(".")[0]).joinpath("subjects", "families")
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
    size_m: tuple[Positive, Positive] | None = None
    width_m: Positive | None = None
    height_scale_m: NonNegative | None = None
    provenance: Provenance | None = None


class Maps(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """A surface a folder of maps holds, with the meters it spans and its relief in meters where stated."""

    folder: Path
    width: float | None = None
    size: tuple[float, float] | None = None
    relief: float | None = None
    provenance: Provenance | None = None

    @classmethod
    def of(cls, folder: Path, width: float | None = None, /) -> "Outcome[Maps]":
        """Reads a folder with what the `source.json` beside its maps states, `width` standing for one it leaves out."""
        record = RecordFile(path=folder / "source.json", decoder=msgspec.json.Decoder(_Stated))

        def spanned(held: _Stated, /) -> "Maps":
            span = min(held.size_m) if held.size_m else held.width_m or width
            return cls(folder=folder.resolve(), width=span, size=held.size_m, relief=held.height_scale_m, provenance=held.provenance)

        return record.found().map(lambda found: spanned(found.default_value(_Stated())))

    @cached_property
    def files(self) -> tuple[Path, ...]:
        """Maps of the folder, without the picture that previews them."""
        return tuple(sorted(file for file in self.folder.iterdir() if file.is_file() and file.suffix.lower() in PICTURES - FILMS and "preview" not in words(file.stem.casefold())))

    @cached_property
    def channels(self) -> Mapping[MapKind, Path]:
        """Source maps by the same roles used when constructing their shader."""
        return {kind: file for file in self.files for kind in map_kind(file).to_list()}


type Source = Design | Maps | Pictures


class Subject(msgspec.Struct, frozen=True, kw_only=True):
    """The identified candidate, its source, and its intended comparison."""

    name: str
    token: str
    source: Source
    title: str = ""
    width: float | None = None
    families: frozenset[str] = frozenset()
    kind: Medium = Medium.MATERIAL
    anchor: Anchor | None = None
    missing: str = ""


class Row(msgspec.Struct, frozen=True, kw_only=True):
    """An authored design with its opponent, or an explicit map specimen."""

    name: str = ""
    title: str = ""
    maps: str = ""
    width: Positive | None = None
    formed: tuple[Mapping[str, object], ...] = ()
    weathered: tuple[Mapping[str, object], ...] = ()
    missing: str = ""


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def families() -> Mapping[str, tuple[Row, ...]]:
    """Reads the rows this product holds, one file a family."""
    decode = msgspec.json.Decoder(tuple[Row, ...]).decode
    return {file.name.partition(".")[0]: decode(file.read_bytes()) for file in sorted(FAMILIES.iterdir(), key=str)}


def related(stages: tuple[Mapping[str, object], ...], title: str = "", /) -> frozenset[str]:
    """Names the families that hold a design of the same first stage or beside the same set, any of which a stranger names a surface by."""
    first = next((stage.get("stage") for stage in stages), None)
    formed = {family: tuple(row for row in rows if row.formed) for family, rows in families().items()}
    return frozenset(family for family, rows in formed.items() if any(title and row.title == title for row in rows) or 2 * sum(row.formed[0].get("stage") == first for row in rows) > len(rows) > 0)


def subjects(token: str, library: Path, /, *, rate: float | None = None) -> Outcome[tuple[Subject, ...]]:
    """Decodes one word of the command line into the subjects it names.

    A folder with a map of heights or normals is a surface, one of numbered pictures a film, and any
    other each of its pictures. A JSON file or JSON text is a design document or a list of rows, all
    of them or the one named after `#`. A family or a row this product holds names its rows, and
    `stage/preset+stage/preset` a chain of presets.

    Returns:
        Subjects, or the fault of a file that cannot be read or a word that names nothing.
    """
    inline = token.lstrip().startswith(("{", "["))
    place, _, chosen = ("design.json", "", "") if inline else token.partition("#")
    path = Path(place)

    def numbered(file: Path, /) -> tuple[tuple[bool, int, str], ...]:
        return tuple((part.isdigit(), int(part) if part.isdigit() else 0, part) for part in re.split(r"(\d+)", file.name))

    def pictured(files: tuple[Path, ...], /) -> Subject:
        first = files[0].resolve()
        sequence = len(files) > 1
        name = str(first.parent if sequence else first)
        kind = Medium.FILM if sequence or first.suffix.lower() in FILMS else Medium.SCENE
        indices = tuple(int(re.findall(r"\d+", file.stem)[-1]) for file in files if sequence)
        captures = tuple(Capture(file=str(file.resolve()), index=number - indices[0], rate=rate) for file, number in zip(files, indices, strict=False)) or (Capture(file=str(first)),)
        source = Pictures(name=name, kind=kind, captures=captures, provenance=Provenance(route=Route.PICTURE))
        return Subject(name=name, token=name, kind=kind, source=source, families=frozenset(families().keys() & {first.parent.name}))

    def captured(held: Pictures, /) -> tuple[Subject, ...]:
        captures = tuple(msgspec.structs.replace(capture, file=str((path.parent / capture.file).resolve())) for capture in held.captures)
        return (Subject(name=held.name, token=token, kind=held.kind, source=msgspec.structs.replace(held, captures=captures), families=held.families, anchor=held.anchor),)

    def rowed(family: str, row: Row, /) -> Outcome[Subject]:
        stages = (*row.formed, *row.weathered)
        source: Outcome[Source]
        match row:
            case Row(formed=(_, *_), maps=""):
                source = Ok(Design(formed=row.formed, weathered=row.weathered))
            case Row(formed=(), weathered=(), maps=name) if name:
                source = mapped(library, name, row.width)
            case _:
                return Error(Fault.of(Reason.UNMET, row.name, member="an authored design, explicit map set or captured output"))
        return source.map(
            lambda held: Subject(
                name=f"{family}/{row.name}",
                token=token,
                source=held,
                title=row.title,
                width=row.width,
                families=related(stages, row.title) | (({family} & families().keys()) - {"calibration"}),
                missing=row.missing,
            )
        )

    def listed(held: tuple[Row, ...] | Row, /) -> Outcome[tuple[Subject, ...]]:
        rows = (msgspec.structs.replace(held, name=held.name or path.stem[:80]),) if isinstance(held, Row) else tuple(row for row in held if chosen in {"", row.name})
        return accumulated(rowed(path.parent.name if isinstance(held, Row) else path.stem, row) for row in rows) if rows else Error(Fault.of(Reason.ABSENT, place, member=chosen))

    def decoded(raw: bytes, /) -> Outcome[tuple[Subject, ...]]:
        try:
            match msgspec.json.decode(raw):
                case {"captures": _} as manifest:
                    return Ok(captured(msgspec.convert(manifest, Pictures)))
                case rows:
                    return listed(msgspec.convert(rows, tuple[Row, ...] | Row))
        except msgspec.DecodeError as error:
            return Error(Fault.of(Reason.INVALID, place[:80], error))

    match path:
        case _ if inline:
            return decoded(token.encode())
        case _ if path.is_dir():
            files = tuple(sorted((file for file in path.iterdir() if file.suffix.lower() in PICTURES | FILMS and file.is_file()), key=numbered))
            sequence = len({re.sub(r"\d+(?!.*\d)", "#", file.stem) for file in files}) == 1 < len(files) and all(
                file.suffix.lower() in PICTURES - FILMS and re.search(r"\d", file.stem) for file in files
            )

            def held(maps: Maps, /) -> tuple[Subject, ...]:
                whole = (Subject(name=f"{path.parent.name}/{path.name}", token=token, source=maps),)
                roles = maps.channels.keys()
                surface = roles & {MapKind.DISPLACEMENT, MapKind.NORMAL, MapKind.NORMAL_DX, MapKind.BUMP} or (MapKind.BASE_COLOR in roles and len(roles) > 1)
                return whole if surface else (pictured(files),) if sequence else tuple(pictured((file,)) for file in files)

            return Maps.of(path).map(held) if files else Error(Fault.of(Reason.ABSENT, path, member="picture, clip or material maps"))
        case _ if path.is_file() and path.suffix.lower() in PICTURES | FILMS:
            return Ok((pictured((path,)),))
        case _ if path.is_file():
            return catch(Path.read_bytes, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNREADABLE, path)).bind(decoded)
        case _:
            rows = tuple((family, row) for family, held in families().items() for row in held if token in {family, row.name, f"{family}/{row.name}"})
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
def folders(library: Path, /) -> tuple[Path, ...]:
    """Discovers library sets once while retaining competing matches for a title."""
    return tuple(folder for level in ("*/*/", "*/*/*/") for folder in library.glob(level))


def mapped(library: Path, title: str, width: float | None, /) -> Outcome[Maps]:
    """Resolves one titled map set without choosing arbitrarily between duplicate folders."""
    match tuple(folder for folder in folders(library) if folder.name == title):
        case (folder,):
            return Maps.of(folder, width)
        case ():
            return Error(Fault.of(Reason.ABSENT, library, member=title))
        case competing:
            return Error(Fault.of(Reason.INVALID, title, competing))


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ()
