"""What a word of the command line names, and what that thing stands beside."""

from collections.abc import Iterable
from difflib import get_close_matches
from itertools import chain
from pathlib import Path
import re
from typing import Final

from expression import Error, Ok
import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Anchor, Capture, Captures, CLIPS, described, Provenance, Route, Scale, STILLS
from rasm.mahak.subjects.designs import Design, Document
from rasm.mahak.subjects.maps import Maps, titled
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Positive
from rasm.records.files import read_bytes

# --- [VALUES] ---------------------------------------------------------------------------

MANIFEST: Final = "captures.json"

# --- [TYPES] ----------------------------------------------------------------------------


class Row(Document, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """One entry of a comparison list: a design, or the title of a map set, with the title of what it stands beside in the reference library.

    `width` is the meters its reference spans where that states none, `thickness` the meters light from behind crosses
    in it, `families` more names that count as recognizing it and `missing` what the design cannot show yet.
    """

    name: str = ""
    medium: Medium = Medium.MATERIAL
    title: str = ""
    maps: str = ""
    width: Positive | None = None
    thickness: Positive | None = None
    families: frozenset[str] = frozenset()
    missing: str = ""


class Subject(msgspec.Struct, frozen=True, kw_only=True):
    """One thing to compare, with the names a judge may give it and what it stands beside.

    `word` names it again on the command line. `medium` is None where neither it nor the caller states one. `title`
    finds its reference in the library and `reference` in a file. `families` are the names that count as recognizing it.
    """

    name: str
    word: str
    source: Design | Maps | Captures
    medium: Medium | None = None
    title: str = ""
    reference: Path | None = None
    width: float | None = None
    thickness: float | None = None
    families: frozenset[str] = frozenset()
    anchor: Anchor | None = None
    missing: str = ""

    @property
    def description(self) -> str:
        """What its word was read as."""
        match self.source:
            case Design(document=document):
                return f"design of {' + '.join('/'.join(str(stage[key]) for key in ('stage', 'base') if key in stage) for stage in document.stages)}"
            case Maps(channels=channels, width=width):
                return f"maps of {', '.join(kind.name.casefold().replace('_', ' ') for kind in channels)}{f' over {width:g} m' if width else ''}"
            case Captures(captures=(first, *others), provenance=origin):
                extent = f", {first.width:g} m across ({origin.scale})" if first.width else ""
                return f"{origin.route} {Path(first.file).name}{f' and {len(others)} more' if others else ''}{extent}"
            case Captures():
                return "no picture"

    @property
    def lacking(self) -> tuple[str, ...]:
        """What it leaves unsaid of itself that a complete grade needs."""
        match self.source:
            case Design():
                stated: tuple[str, ...] = ()
            case Maps(width=width, origin=origin):
                stated = *(() if width else ("width",)), *msgspec.structs.replace(origin, renderer=Route.CPU, output_transform=Route.CPU).lacking
            case Captures(provenance=provenance):
                stated = provenance.lacking
        return (*(("medium",) if self.medium is None else ()), *stated, *filter(None, (self.missing,)))


class Catalog(msgspec.Struct, frozen=True, kw_only=True):
    """Where words are looked up, with what a caller states of pictures and map sets that say nothing themselves.

    `library` are the folders holding references by title, and `presets` tells whether a material library can read
    presets joined by `+` as a design.
    """

    library: tuple[Path, ...] = ()
    presets: bool = False
    medium: Medium | None = None
    width: float | None = None
    rate: float | None = None

    # --- [WORDS]

    def subjects(self, word: str, /) -> tuple[Outcome[Subject], ...]:
        """Decodes one word into the subjects it names, each with its own faults so that a list keeps the rows that read.

        A word is JSON text, a picture, clip or JSON file, a folder of them, a title of the reference library or, for
        a material library, `stage/preset+stage/preset`. `list.json#name` picks one row of a list.

        Returns:
            One outcome per subject, or the fault of a file that cannot be read or a word that names nothing.
        """
        text = word.lstrip().startswith(("{", "["))
        place, _, chosen = (word, "", "") if text or Path(word).expanduser().exists() else word.partition("#")
        path = Path("design" if text else place).expanduser().resolve()
        match path:
            case _ if text:
                return self._stated(word.encode(), path, word, "")
            case _ if path.is_dir():
                return self._folder(path)
            case _ if path.is_file() and path.suffix.lower() in STILLS | CLIPS:
                return (self._loose((path,)),)
            case _ if path.is_file():
                match read_bytes(path):
                    case Ok(raw):
                        return self._stated(raw, path, str(path), chosen)
                    case Error() as refused:
                        return (refused,)
            case _:
                return self._named(word, path)

    def subject(self, word: str, /) -> Outcome[Subject]:
        """Decodes a word that names one thing."""
        match self.subjects(word):
            case (only,):
                return only
            case several:
                return Error(Fault.of(Reason.OUTSIDE, word, f"{len(several)} subjects", member="one subject"))

    def opposite(self, subject: Subject, /) -> Outcome[Subject | None]:
        """Finds what a subject says it stands beside, None where it names nothing."""
        beside = msgspec.structs.replace(self, medium=subject.medium, width=subject.width or self.width)
        match subject:
            case Subject(reference=Path() as path):
                return beside.subject(str(path))
            case Subject(title=title) if title:
                return titled(self.library, title).bind(lambda folder: beside.subject(str(folder)))
            case _:
                return Ok(None)

    def _named(self, word: str, path: Path, /) -> tuple[Outcome[Subject], ...]:
        match titled(self.library, word), Document.chain(word) if self.presets else None:
            case Ok(folder), _:
                return self.subjects(str(folder))
            case Error((Fault(reason=Reason.ABSENT),)), Document() as design:
                return (self._row(Row(formed=design.formed), word, word, path),)
            case Error((Fault(reason=Reason.ABSENT),)), None:
                return (Error(_absent(path.parent if path.parent.is_dir() else "No file, folder or library title", path.name, (file.name for file in path.parent.glob("*")))),)
            case Error() as refused, _:
                return (refused,)

    # --- [FILES]

    def _folder(self, folder: Path, /) -> tuple[Outcome[Subject], ...]:
        """Reads a folder as its capture manifest, one map set, one clip of numbered stills, each of its pictures or the lists below it."""
        files = tuple(sorted((file for file in folder.iterdir() if file.suffix.lower() in STILLS | CLIPS), key=_ordered))
        numbered = len({re.sub(r"\d+(?!.*\d)", "#", file.stem) for file in files}) == 1 < len(files) and all(file.suffix.lower() in STILLS and re.search(r"\d", file.stem) for file in files)
        manifest, documents = folder / MANIFEST, sorted(folder.rglob("*.json"))
        match Maps.of(folder, self.width):
            case _ if manifest.is_file():
                return self.subjects(str(manifest))
            case Error() as refused:
                return (refused,)
            case Ok(maps) if maps.surface:
                name = f"{folder.parent.name}/{folder.name}"
                return (Ok(Subject(name=name, word=str(folder), source=maps, medium=Medium.MATERIAL, reference=maps.reference, width=maps.width)),)
            case _ if files:
                return tuple(map(self._loose, (files,) if numbered else ((file,) for file in files)))
            case _ if documents:
                return tuple(chain.from_iterable(self.subjects(str(document)) for document in documents))
            case _:
                return (Error(Fault.of(Reason.ABSENT, folder, member="picture, clip, map set, manifest or list")),)

    def _stated(self, raw: bytes, path: Path, word: str, chosen: str, /) -> tuple[Outcome[Subject], ...]:
        """Reads JSON as a capture manifest, one design or a list of rows, whose file is named by the word a stranger calls them."""
        try:
            match msgspec.json.decode(raw):
                case {"captures": _} as manifest:
                    return (Ok(self._captured(msgspec.convert(manifest, Captures), path, word)),)
                case list() as listed:
                    rows = msgspec.convert(listed, tuple[Row, ...])
                case design:
                    row = msgspec.convert(design, Row)
                    return (self._row(row, row.name or path.stem, word, path),)
        except msgspec.DecodeError as error:
            return (Error(Fault.of(Reason.INVALID, path, error)),)
        picked = tuple(msgspec.structs.replace(row, families=row.families | {path.stem}) for row in rows if chosen in {"", row.name})
        return tuple(self._row(row, f"{path.stem}/{row.name}", f"{word}#{row.name}", path) for row in picked) or (Error(_absent(path, chosen or "row", (row.name for row in rows))),)

    def _captured(self, held: Captures, path: Path, word: str, /) -> Subject:
        """Resolves every file of a manifest from its own folder."""

        def placed(file: str, /) -> str:
            return str((path.parent / file).resolve()) if file else ""

        captures = tuple(
            msgspec.structs.replace(capture, file=placed(capture.file), card=None if capture.card is None else msgspec.structs.replace(capture.card, file=placed(capture.card.file)))
            for capture in held.captures
        )
        medium = held.medium or self.medium
        return Subject(
            name=held.name,
            word=word,
            source=msgspec.structs.replace(held, medium=medium, captures=captures),
            medium=medium,
            reference=Path(placed(held.reference)) if held.reference else None,
            thickness=next((capture.thickness for capture in captures if capture.thickness), None),
            families=held.families,
            anchor=held.anchor,
        )

    def _loose(self, files: tuple[Path, ...], /) -> Outcome[Subject]:
        """Describes pictures without a manifest: one alone, the frames of a clip or, in a medium seen as stills first, the places of one thing."""
        first, several = files[0], len(files) > 1
        place = first.parent if several else first
        clip = first.suffix.lower() in CLIPS
        moving = clip or (several and (self.medium is None or self.medium.views[0].shot.rate is not None))

        def taken(readings: tuple[tuple[Capture, Provenance], ...], /) -> Subject:
            capture, origin = readings[0]
            captures = (
                tuple(Capture(file=str(file), index=_number(file) - _number(first) if several else None, rate=self.rate, width=self.width) for file in files)
                if moving
                else tuple(msgspec.structs.replace(own, place=at, width=self.width or own.width) for at, (own, _) in enumerate(readings, int(several)))
            )
            scale = Scale.STATED if self.width is not None else max((held.scale for _, held in readings), key=tuple(Scale).index)
            source = Captures(name=str(place), medium=self.medium, provenance=msgspec.structs.replace(origin, scale=scale), captures=captures)
            return Subject(name=source.name, word=source.name, source=source, medium=self.medium, width=self.width or capture.width)

        read = Ok(((Capture(file=str(first)), Provenance(route=Route.PICTURE, input=first.name)),)) if clip else accumulated(map(described, files[:1] if moving else files))
        return read.map(taken)

    def _row(self, row: Row, name: str, word: str, path: Path, /) -> Outcome[Subject]:
        """Forms the subject of a row, its pictures found in the folder of its title or beside its own file."""
        document = Document(formed=row.formed, weathered=row.weathered, fields=row.fields, source=row.source)
        source: Outcome[Design | Maps]
        match row.stages, row.maps:
            case (_, *_), "":
                titles = titled(self.library, row.title).map(lambda folder: (folder, path.parent)) if document.pictures and row.title else Ok((path.parent,))
                source = titles.bind(lambda folders: Design.of(document, folders))
            case (), title if title:
                source = titled(self.library, title).bind(lambda folder: Maps.of(folder, row.width))
            case _:
                return Error(Fault.of(Reason.UNMET, name, member="either stages of a design or the title of a map set"))
        return source.map(
            lambda held: Subject(name=name, word=word, source=held, medium=row.medium, title=row.title, width=row.width, thickness=row.thickness, families=row.families, missing=row.missing)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _absent(owner: object, name: str, others: Iterable[str], /) -> tuple[Fault, *tuple[Fault, ...]]:
    near = get_close_matches(name, dict.fromkeys(others))
    return Fault.of(Reason.ABSENT, owner, f"Close: {', '.join(near)}" if near else None, member=name)


def _ordered(file: Path, /) -> tuple[tuple[bool, int, str], ...]:
    return tuple((part.isdigit(), int(part) if part.isdigit() else 0, part) for part in re.split(r"(\d+)", file.name))


def _number(file: Path, /) -> int:
    return int(re.findall(r"\d+", file.stem)[-1])
