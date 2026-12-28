"""What a word of the command line names, and what that thing stands beside."""

from collections.abc import Iterable, Mapping
import copy
from difflib import get_close_matches
from functools import partial
from itertools import chain
from pathlib import Path
import re
from typing import Final

from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Anchor, Capture, Captures, described, INCH, metered, Provenance, Reading, Route, Ruler, STILLS
from rasm.mahak.subjects.surfaces import Design, Document, Maps, shelved, titled
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import Channel, Conditions, View
from rasm.rasters.files.clips import Clip
from rasm.rasters.files.photos import SUFFIXES
from rasm.records.faults import accumulated, completed, Fault, Faults, Outcome, Reason
from rasm.records.fields import Positive
from rasm.records.files import nearest_folder, read_bytes
from rasm.records.iterables import grouped
from rasm.records.names import words

# --- [VALUES] ---------------------------------------------------------------------------

LIST: Final = "comparisons.json"
MANIFEST: Final = "captures.json"
PICTURES: Final = STILLS | SUFFIXES | Clip.suffixes
UNITS: Final[Mapping[str, float]] = {"": 1.0, "m": 1.0, "cm": 0.01, "mm": 0.001, "in": INCH}

# --- [TYPES] ----------------------------------------------------------------------------


class Row(Document, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """One entry of a comparison list: a `candidate` by its word or a design in place of one, and the word of what it stands beside.

    Paths start at the folder of the list. `width` is the meters both span, whatever a supplier or a camera says of
    them, `thickness` the meters light from behind crosses in the thing, `families` more names that count as
    recognizing it and `missing` what the candidate cannot show yet.
    """

    name: str = ""
    medium: Medium | None = None
    candidate: str = ""
    reference: str = ""
    width: Positive | None = None
    thickness: Positive | None = None
    families: frozenset[str] = frozenset()
    missing: str = ""


class Subject(msgspec.Struct, frozen=True, kw_only=True):
    """One thing to compare, with the names a judge may give it and what it stands beside.

    `word` names it again on the command line, from any folder and from the home of any machine. `medium` is None where neither it nor the caller states one.
    `reference` is the word of what it stands beside, its path starting at `folder`, and `width` the meters its row
    states for both. `families` are the names that count as recognizing it.
    """

    name: str
    word: str
    source: Design | Maps | Captures
    medium: Medium | None = None
    reference: str = ""
    folder: Path = Path()
    width: float | None = None
    thickness: float | None = None
    families: frozenset[str] = frozenset()
    anchor: Anchor | None = None
    missing: str = ""


class Catalog(msgspec.Struct, frozen=True, kw_only=True):
    """Where words are looked up, with what a caller states of pictures and map sets that say nothing themselves.

    `cache` keeps camera raw and HEIC photographs developed. `folder` is where relative paths start, `library` the
    folders holding references by title, and `presets` tells whether a material library can read materials joined by
    `+` as a design. `width` is the meters a thing spans, which wins over its supplier, a scanner and a camera.
    Numbered pictures of a folder are the frames of a clip where a `rate` plays them or their medium has clips alone,
    and stills otherwise.
    """

    cache: Path
    folder: Path = Path()
    library: tuple[Path, ...] = ()
    presets: bool = False
    medium: Medium | None = None
    width: float | None = None
    rate: float | None = None

    def subjects(self, word: str, /) -> tuple[Outcome[Subject], ...]:
        """Decodes one word into the subjects it names, each with its own faults so that a list keeps the rows that read.

        A word is a picture or clip, a folder holding the pictures or the maps of one thing, a comparison list, a
        manifest or a design in JSON, a title of the reference library or, for a material library, finished materials
        and stages with a preset, `satin_copper+material_scratches/ticks`. Behind a `#` stands one row of a list,
        `stone#granite`, one variant of a design, `poster.json#torn`, or what a person knows of the pictures, as
        `told` reads it: `wall.jpg#80cm,photograph,raking`.

        Every picture of a folder is taken for one thing, so several things are several words, `folder/*`.

        Returns:
            One outcome per subject, or the fault of a file that cannot be read or a word that names nothing.
        """
        if word.lstrip().startswith(("{", "[")):
            return _stated(self, Ok(word.encode()), (self.folder / "design").resolve(), word)
        place, _, said = (word, "", "") if (self.folder / Path(word).expanduser()).exists() else word.partition("#")
        match self._placed(place), Document.chain(word) if self.presets else None:
            case Error((Fault(reason=Reason.ABSENT),)), Document() as document:
                called = frozenset(str(stage["chain"]).replace("_", " ") for stage in document.stages if "chain" in stage)
                design = Design(document=document, folder=self.folder, library=self.library)
                return (Ok(Subject(name=word, word=word, source=design, medium=design.medium, families=called)),)
            case Error() as refused, _:
                return (refused,)
            case Ok(path), _:
                return _read(self, path, spelled(path), said)

    def subject(self, word: str, /) -> Outcome[Subject]:
        """Decodes a word that names one thing."""
        match self.subjects(word):
            case (only,):
                return only
            case several:
                return Error(Fault.of(Reason.OUTSIDE, word, f"{len(several)} subjects", member="one subject"))

    def opposite(self, subject: Subject, word: str | None = None, /) -> Outcome[Subject | None]:
        """Finds what a subject stands beside, by a `word` of the caller or its own, None where neither names anything."""
        beside = copy.replace(self, medium=subject.medium, width=subject.width or self.width)
        match word, subject.reference:
            case str(), _:
                return beside.subject(word)
            case None, "":
                return Ok(None)
            case None, named:
                return copy.replace(beside, folder=subject.folder).subject(named).map_error(partial(owned, subject.name))

    def _placed(self, place: str, /) -> Outcome[Path]:
        """Finds a file or folder by its path, or a folder by its title in the library."""
        path = (self.folder / Path(place).expanduser()).resolve()
        if path.exists():
            return Ok(path)
        match titled(self.library, place):
            case Error((Fault(reason=Reason.ABSENT),)):
                near = nearest_folder(path.parent)
                close = get_close_matches(path.relative_to(near).parts[0], dict.fromkeys(chain((entry.name for entry in near.iterdir()), shelved(self.library))))
                needs = (
                    *(("a material needs --source, the library that forms it",) if not self.presets and Document.chain(place) is not None else ()),
                    *(("a title needs the --library that holds it",) if not self.library and not path.suffix else ()),
                )
                return Error(Fault.of(Reason.ABSENT, near, f"Close: {', '.join(close)}" if close else ", and ".join(needs).capitalize() or None, member=place))
            case found:
                return found


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FILES]


def _read(catalog: Catalog, path: Path, word: str, said: str, /) -> tuple[Outcome[Subject], ...]:
    """Reads a file by its kind, or a folder as the list or manifest it holds, else as one thing: the maps of a surface or every picture in it. A folder without pictures stands for the only folder in it, or for the lists below it."""
    entries = tuple(sorted(entry for entry in path.iterdir() if not entry.name.startswith("."))) if path.is_dir() else ()
    files, inner = _pictures(entries), tuple(filter(Path.is_dir, entries))
    maps = tuple(file for file in files if file.suffix.lower() in STILLS and "preview" not in words(file.stem.casefold()))
    held = next((path / name for name in (LIST, MANIFEST) if (path / name).is_file()), None)

    def whole(state: Captures, /) -> tuple[Outcome[Subject], ...]:
        return (told(said).bind(lambda known: _captured(catalog, state, path, f"{word}#{said}" if said else word, known)),)

    def surface(known: Captures, /) -> Outcome[Subject]:
        name, stated = f"{path.parent.name}/{path.name}", known.captures[0]
        read = Maps.of(path, maps, stated.ruler or stated.width or catalog.width)
        return read.map(lambda own: Subject(name=name, word=f"{word}#{said}" if said else word, source=own, medium=Medium.MATERIAL, reference=own.reference, folder=path))

    match files, inner:
        case _ if held is not None:
            return _stated(catalog, read_bytes(held), held, spelled(held) if held.name == LIST else word, said)
        case _ if path.is_file() and path.suffix.lower() in PICTURES:
            return whole(Captures(captures=(Capture(file=path.name),)))
        case _ if path.is_file():
            return _stated(catalog, read_bytes(path), path, word, said)
        case (_, *_), _:
            match Maps.recognized(maps):
                case Ok(True):
                    return (told(said).bind(surface),)
                case Ok(_):
                    return whole(Captures())
                case Error() as refused:
                    return (refused,)
        case (), (only,):
            return _read(catalog, only, word, said)
        case _:
            kinds = ", ".join(sorted({entry.suffix.lower() for entry in entries if entry.suffix}))
            has = f"Each folder in it is a word of its own: {', '.join(f'{word}/{folder.name}' for folder in inner)}" if inner else f"It has {kinds}" if kinds else None
            nothing = Error(Fault.of(Reason.ABSENT, path, has, member="picture, clip, map set, manifest or list this reads"))
            return tuple(chain.from_iterable(_stated(catalog, read_bytes(file), file, spelled(file), said) for file in sorted(path.rglob(LIST)) or sorted(path.rglob("*.json")))) or (nothing,)


def _stated(catalog: Catalog, read: Outcome[bytes], path: Path, word: str, said: str = "", /) -> tuple[Outcome[Subject], ...]:
    """Reads a file that is no picture as JSON: a list of rows, whose file, or whose folder for a `comparisons.json`, is named by the word a stranger calls them, one row or design, or a manifest."""
    near, whole = copy.replace(catalog, folder=path.parent), f"{word}#{said}" if said else word
    match read:
        case Ok(raw) if raw.lstrip().startswith((b"{", b"[")):
            pass
        case Ok():
            return (Error(Fault.of(Reason.UNREADABLE, path, f"Nothing here reads {path.suffix or 'such a file'}. Export a picture as TIFF, PNG or JPEG")),)
        case Error() as refused:
            return (refused,)
    try:
        match msgspec.json.decode(raw):
            case list(listed):
                rows = msgspec.convert(listed, tuple[Row, ...])
            case ({"formed": _} | {"candidate": _}) as single:
                row = msgspec.convert(single, Row)
                return (_row(near, row, "-".join(filter(None, (row.name or path.stem, said))), whole, said),)
            case manifest:
                state = msgspec.convert(manifest, Captures)
                return (told(said).bind(lambda known: _captured(near, state, path, whole, known)),)
    except msgspec.DecodeError as error:
        return (Error(Fault.of(Reason.INVALID, path, error)),)
    title, (chosen, _, variant) = path.parent.name if path.name == LIST else path.stem, said.partition("#")
    named = grouped((row.name or Path(row.candidate.partition("#")[0]).stem or f"{at}", row) for at, row in enumerate(rows, 1))
    return tuple(
        _row(near, copy.replace(same[0], families=same[0].families | {title}), "-".join(filter(None, (f"{title}/{name}", variant))), f"{word}#{said or name}", variant).map_error(
            partial(owned, f"{title}/{name}")
        )
        if len(same) == 1
        else Error(Fault.of(Reason.INVALID, path, f"{len(same)} rows are named {name}"))
        for name, same in named.items()
        if chosen in {"", name}
    ) or (Error(Fault.of(Reason.ABSENT, path, f"Close: {', '.join(close)}" if (close := get_close_matches(chosen, named)) else None, member=chosen or "row")),)


def _row(catalog: Catalog, stated: Row, name: str, word: str, variant: str = "", /) -> Outcome[Subject]:
    """Forms the subject of a row, or of one variant of its design, its paths starting at the folder of its list."""

    def formed(row: Row, /) -> Outcome[Subject]:
        match row.stages, row.candidate:
            case (_, *_), "":
                document = msgspec.convert({part: getattr(row, part) for part in Document.__struct_fields__}, Document)
                design = Design(document=document, folder=catalog.folder, library=catalog.library)
                return Ok(Subject(name=name, word=word, source=design, medium=row.medium or design.medium))
            case (), str(candidate) if candidate:
                return copy.replace(catalog, medium=row.medium or catalog.medium, width=row.width or catalog.width).subject(candidate)
            case _:
                return Error(Fault.of(Reason.UNMET, "the row", member="either a candidate or the stages of a design"))

    def whole(held: Subject, /) -> Subject:
        return copy.replace(
            held,
            name=name,
            word=word,
            reference=stated.reference or held.reference,
            folder=catalog.folder if stated.reference else held.folder,
            width=stated.width,
            thickness=stated.thickness or held.thickness,
            families=held.families | stated.families,
            missing=stated.missing,
        )

    return (stated.variant(variant) if variant else Ok(stated)).bind(formed).map(whole)


# --- [PICTURES]


def _captured(catalog: Catalog, held: Captures, path: Path, word: str, known: Captures, /) -> Outcome[Subject]:
    """Completes a manifest by what a person knows of it and what the names and headers of its pictures say, loose pictures being a manifest that says nothing.

    Returns:
        The subject, without the pictures of a pattern that nothing reads as long as another one is left, or the faults of those a manifest names.
    """
    folder, name, medium = path if path.is_dir() else path.parent, held.name or f"{path.parent.name}/{path.name}", held.medium or catalog.medium
    provenance = copy.replace(held.provenance, route=known.provenance.route if held.provenance.route is Route.PICTURE else held.provenance.route)

    def subject(faults: tuple[Fault, ...], readings: tuple[Reading, ...], /) -> Subject:
        rows = tuple(metered(readings))
        captures, aside = tuple(first.capture for first, *_ in rows), tuple(Path(reading.capture.file).name for _, *others in rows for reading in others)
        origin = provenance.filled(*(first.origin for first, *_ in rows))
        settings = {**origin.settings, **({"exposures": f"metered, with {', '.join(aside)} set aside"} if aside else {})}
        source = copy.replace(origin, specimen=origin.specimen or name, input=origin.input or f"{path.parent.name}/{path.name}", settings=settings)
        return Subject(
            name=name,
            word=word,
            source=copy.replace(held, medium=medium, provenance=source, captures=captures, omitted=(*held.omitted, *(fault.message for fault in faults))),
            medium=medium,
            reference=held.reference,
            folder=folder,
            thickness=next((capture.thickness for capture in captures if capture.thickness is not None), None),
            families=held.families,
            anchor=held.anchor,
        )

    rows = tuple(row.over(known.captures[0]).over(Conditions(width=catalog.width)) for row in held.captures or (Capture(file="*"),))
    apart = frozenset((folder / row.file).resolve() for row in rows)
    read = tuple((described(capture, catalog.cache, provenance.route), (folder / row.file).exists()) for row in rows for capture in _spread(copy.replace(catalog, medium=medium), row, folder, apart))
    kept = tuple(outcome for outcome, stated in read if stated or isinstance(outcome, Ok))
    faults = tuple(chain.from_iterable(outcome.error for outcome, stated in read if isinstance(outcome, Error) and not stated))
    return accumulated(kept).map(partial(subject, faults)) if kept else accumulated(outcome for outcome, _ in read).map(partial(subject, ()))


def _spread(catalog: Catalog, row: Capture, folder: Path, apart: frozenset[Path], /) -> tuple[Capture, ...]:
    """Finds the pictures of a row, a pattern standing for all that no other row names, and reads what their names tell and the row does not.

    Numbered pictures of a pattern are the moments of a clip where a rate plays them, or where their medium has clips
    alone and no number is missing. Any other name can tell a light, `raking-2.jpg`, or a view of the medium and what
    it is shown in, `hand-raking.jpg`.

    Returns:
        One capture for each picture, or the row by its path where it names none.
    """
    stated = row if row.card is None or not row.card.file else copy.replace(row, card=copy.replace(row.card, file=str((folder / row.card.file).resolve())))
    found = () if (folder / row.file).exists() else tuple(file for file in _pictures(folder.glob(row.file)) if file not in apart)
    numbers = tuple(int(digits[-1]) for file in found if file.suffix.lower() not in Clip.suffixes and (digits := re.findall(r"\d+", file.stem)))
    rate, views = row.rate or catalog.rate, () if catalog.medium is None else catalog.medium.views
    played = rate is not None or (bool(views and numbers) and all(view.shot.rate is not None for view in views) and numbers[-1] - numbers[0] == len(found) - 1)
    names = {**{light: Conditions(light=light) for light in Light}, **{"-".join(condition.names): condition for view in views for condition in view.conditions()}}

    def named(file: Path, /) -> Capture:
        said = names.get(re.sub(r"-(place)?\d+$", "", re.sub(r"[\s_]+", "-", file.stem.casefold())), Conditions())
        return copy.replace(stated.over(said), file=str(file), specimen=file.stem if stated.specimen == "*" else stated.specimen)

    match found:
        case (_, _, *_) if played and len(numbers) == len(found) and len({re.sub(r"\d+(?!.*\d)", "", file.stem) for file in found}) == 1:
            return tuple(copy.replace(stated, file=str(file), index=number - numbers[0], rate=rate) for file, number in zip(found, numbers, strict=True))
        case _:
            return tuple(map(named, found or ((folder / row.file).resolve(),)))


# --- [WORDS]


def told(text: str, /) -> Outcome[Captures]:
    """Reads what a person says of some pictures behind their name, by commas, as the manifest that states it.

    A length is what they span, `0.8`, `80cm` or `12in`, and `600dpi` the resolution of a scan. `812,1040,3120,1052=30cm`
    holds a length between two pixels. A word names what they are (`photograph`, `scan`, `render`), their light
    (`raking`), their view (`hand`) or their map (`height`), and `pieces` tells that each shows a piece of its own.

    Returns:
        The manifest of one capture that stands for all of them, or the fault of a word that says nothing.
    """
    pixel, size = r"\d*\.?\d+", r"(?=[\d.]*[1-9])\d*\.?\d+"
    kinds = ("route", (Route.PHOTOGRAPH, Route.SCAN, Route.RENDER)), ("light", Light), ("view", View), ("channel", Channel)
    names = {**{name: {field: name} for field, kind in kinds for name in kind}, "pieces": {"specimen": "*"}}

    def read(part: str, /) -> Outcome[Mapping[str, object]]:
        found = re.fullmatch(rf"(?:(?P<ends>{pixel}(?:,{pixel}){{3}})=)?(?P<length>{size})(?P<unit>dpi|{'|'.join(filter(None, UNITS))}|)", part)
        match (None, "", "") if found is None else (found["ends"], found["length"], found["unit"]):
            case None, "", _ if part in names:
                return Ok(names[part])
            case None, str(length), "dpi" if length:
                return Ok({"route": Route.SCAN, "ruler": Ruler(ends=((0.0, 0.0), (float(length), 0.0)), meters=INCH)})
            case None, str(length), unit if length:
                return Ok({"width": float(length) * UNITS[unit]})
            case str(ends), length, unit if unit in UNITS:
                left, top, right, bottom = map(float, ends.split(","))
                ruler = catch(Ruler, exception=ValueError)(ends=((left, top), (right, bottom)), meters=float(length) * UNITS[unit])
                return ruler.map(lambda held: {"ruler": held}).map_error(partial(Fault.of, Reason.INVALID, f"#{part}"))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, "#", part, member=f"80cm across, 600dpi of a scan, 812,1040,3120,1052=30cm between two pixels, or {', '.join(names)}"))

    def stated(rows: tuple[Mapping[str, object], ...], /) -> Captures:
        held = {"file": "*", **{name: value for row in rows for name, value in row.items()}}
        return Captures(provenance=Provenance(route=msgspec.convert(held.pop("route", Route.PICTURE), Route)), captures=(msgspec.convert(held, Capture),))

    return completed(map(read, filter(None, re.split(r",(?![\d.,]*=)", re.sub(r"\s+", "", text).casefold())))).map(stated)


def spelled(path: Path, /) -> str:
    """Spells a path from the home folder where it lies below it, so another machine finds it too."""
    home = Path.home().resolve()
    return f"~/{path.relative_to(home)}" if path.is_relative_to(home) else str(path)


def owned(name: str, faults: Faults, /) -> Faults:
    """Says which subject some faults keep out, once for each."""
    first, *rest = (fault if fault.subject.partition(": ")[0] == name else copy.replace(fault, subject=f"{name}: {fault.subject}") for fault in faults)
    return first, *rest


def _pictures(files: Iterable[Path], /) -> tuple[Path, ...]:
    """Pictures and clips in the order a person counts them, `10` behind `9`, without the raw file or HEIC a camera wrote beside another still of one name, and without the seconds of film a phone keeps beside its HEIC."""
    shown = tuple(file for file in files if file.suffix.lower() in PICTURES and not file.name.startswith("."))
    stills, photographed = (frozenset(file.stem for file in shown if file.suffix.lower() in suffixes) for suffixes in (STILLS, SUFFIXES))

    def counted(file: Path, /) -> tuple[tuple[tuple[bool, int, str], ...], str]:
        return tuple((part.isdecimal(), int(part) if part.isdecimal() else 0, part) for part in words(file.stem)), file.name

    def alone(file: Path, /) -> bool:
        return file.stem not in (stills if file.suffix.lower() in SUFFIXES else photographed if file.suffix.lower() in Clip.suffixes else ())

    return tuple(sorted(filter(alone, shown), key=counted))
