"""What a word of the command line names, and what that thing stands beside."""

from collections import Counter
from collections.abc import Iterable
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
from rasm.mahak.subjects.captures import Anchor, Capture, Captures, described, INCH, metered, Reading, Route, Ruler, STILLS
from rasm.mahak.subjects.designs import Design, Document
from rasm.mahak.subjects.maps import Maps, shelved, titled
from rasm.mahak.views.frames import Scale
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import Channel
from rasm.rasters.files.clips import Clip
from rasm.rasters.files.photos import SUFFIXES
from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason
from rasm.records.fields import Positive
from rasm.records.files import nearest_folder, read_bytes
from rasm.records.names import words

# --- [VALUES] ---------------------------------------------------------------------------

LIST: Final = "comparisons.json"
MANIFEST: Final = "captures.json"
PICTURES: Final = STILLS | SUFFIXES | Clip.suffixes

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

    @property
    def description(self) -> str:
        """What its word was read as."""
        match self.source:
            case Design(document=document):
                return f"design of {' + '.join('/'.join(str(stage[key]) for key in ('stage', 'base', 'chain') if key in stage) for stage in document.stages)}"
            case Maps(width=width, textures=textures, provenance=origin):
                extent = origin.settings.get("width") or ("of unknown width" if width is None else f"{width:g} m across")
                unread = f"without {', '.join(file.name for file in textures.unmatched)}, which names no map" if textures.unmatched else ""
                return ", ".join(filter(None, (f"maps of {', '.join(kind.name.casefold().replace('_', ' ') for kind in textures.files)}", extent, unread)))
            case Captures(captures=captures, provenance=origin) as held:
                moving = len({capture.file for capture in captures if capture.index is not None})
                first, count = Path(captures[0].file).name, len(captures)
                what = f"clip of {moving} pictures from {first}" if moving else f"{origin.route} {first}{f' and {count - 1} more' if count > 1 else ''}"
                views = dict.fromkeys("/".join(filter(None, (capture.view, capture.light or capture.channel or capture.setting))) for capture in captures if capture.view is not None)
                return ", ".join(filter(None, (what, held.extent, f"showing {', '.join(views)}" if views else "", origin.settings.get("exposures", ""))))

    @property
    def lacking(self) -> tuple[str, ...]:
        """What it leaves unsaid of itself that a complete grade needs."""
        match self.source:
            case Design():
                stated: tuple[str, ...] = ()
            case Maps(width=width, provenance=origin):
                stated = *(("width",) if width is None else ()), *msgspec.structs.replace(origin, renderer=Route.CPU, output_transform=Route.CPU).lacking
            case Captures(captures=captures, provenance=origin):
                shots = () if self.medium is None else tuple(view.shot for view in self.medium.views)
                unmeasured = any(capture.width is None or capture.scale is not Scale.STATED for capture in captures) and (not shots or any(shot.across is not None for shot in shots))
                still = bool(shots) and all(shot.rate is not None for shot in shots) and len(captures) > 1 and all(capture.rate is None for capture in captures)
                hint = f" ({resolution} if a scanner wrote it)" if (resolution := origin.settings.get("resolution", "")) and origin.route is Route.PICTURE else ""
                stated = *((f"measured width{hint}",) if unmeasured else ()), *(("rate, as its pictures are played in order",) if still else ()), *origin.lacking
        return (*(("medium",) if self.medium is None else ()), *stated, *filter(None, (self.missing,)))


class Catalog(msgspec.Struct, frozen=True, kw_only=True):
    """Where words are looked up, with what a caller states of pictures and map sets that say nothing themselves.

    `cache` keeps camera raw and HEIC photographs developed. `folder` is where relative paths start, `library` the
    folders holding references by title, and `presets` tells whether a material library can read materials joined by
    `+` as a design. `width` is the meters a thing spans or a ruler in its picture, which wins over its supplier, a
    scanner and a camera. Numbered pictures of a folder are the frames of a clip where a `rate` plays them, and
    stills without one.
    """

    cache: Path
    folder: Path = Path()
    library: tuple[Path, ...] = ()
    presets: bool = False
    medium: Medium | None = None
    width: float | Ruler | None = None
    rate: float | None = None

    def subjects(self, word: str, /) -> tuple[Outcome[Subject], ...]:
        """Decodes one word into the subjects it names, each with its own faults so that a list keeps the rows that read.

        A word is a picture or clip, a folder holding the pictures or the maps of one thing, a comparison list, a
        manifest or a design in JSON, a title of the reference library or, for a material library, finished materials
        and stages with a preset, `satin_copper+material_scratches/ticks`. Behind a `#` stands one row of a list,
        `list.json#name`, or the size of a picture: `wall.jpg#0.8` is 0.8 m across, `print.tif#600dpi` a scan, and
        `wall.jpg#812,1040,3120,1052=0.3` holds 0.3 m between two pixels.

        Every picture of a folder is taken for one thing, so several things are several words, `folder/*`.

        Returns:
            One outcome per subject, or the fault of a file that cannot be read or a word that names nothing.
        """
        if word.lstrip().startswith(("{", "[")):
            return _stated(self, word.encode(), (self.folder / "design").resolve(), word, "")
        place, _, said = (word, "", "") if (self.folder / Path(word).expanduser()).exists() else word.partition("#")
        match self._placed(place), Document.chain(word) if self.presets else None:
            case Error((Fault(reason=Reason.ABSENT),)), Document() as document:
                called = frozenset(str(stage["chain"]).replace("_", " ") for stage in document.stages if "chain" in stage)
                return (Ok(Subject(name=word, word=word, source=Design(document=document, folder=self.folder, library=self.library), medium=document.medium, families=called)),)
            case Error() as refused, _:
                return (refused,)
            case Ok(path), _ if path.is_file() and path.suffix.lower() not in PICTURES:
                return _read(self, path, spelled(path), said)
            case Ok(path), _:
                match measure(said):
                    case Ok(width):
                        sized, whole = msgspec.structs.replace(self, width=width or self.width), f"{spelled(path)}#{said}" if said else spelled(path)
                        return _folder(sized, path, whole) if path.is_dir() else (_captured(sized, Captures(captures=(Capture(file=path.name),)), path, whole),)
                    case Error() as refused:
                        return (refused,)

    def subject(self, word: str, /) -> Outcome[Subject]:
        """Decodes a word that names one thing."""
        match self.subjects(word):
            case (only,):
                return only
            case several:
                return Error(Fault.of(Reason.OUTSIDE, word, f"{len(several)} subjects", member="one subject"))

    def opposite(self, subject: Subject, word: str | None = None, /) -> Outcome[Subject | None]:
        """Finds what a subject stands beside, by a `word` of the caller or its own, None where neither names anything."""
        beside = msgspec.structs.replace(self, medium=subject.medium, width=subject.width or self.width)
        match word, subject.reference:
            case str(), _:
                return beside.subject(word)
            case None, "":
                return Ok(None)
            case None, named:
                return msgspec.structs.replace(beside, folder=subject.folder).subject(named).map_error(partial(owned, subject.name))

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


def _folder(catalog: Catalog, folder: Path, word: str, /) -> tuple[Outcome[Subject], ...]:
    """Reads a folder as the list it holds, or as one thing: what its manifest states, the maps of a surface or every picture it holds. A folder without pictures stands for the only folder in it, or for the lists below it."""
    entries, listed, manifest = tuple(entry for entry in folder.iterdir() if not entry.name.startswith(".")), folder / LIST, folder / MANIFEST
    files, inner = _pictures(entries), tuple(filter(Path.is_dir, entries))
    maps = tuple(file for file in files if file.suffix.lower() in STILLS and "preview" not in words(file.stem.casefold()))
    match files, inner:
        case _ if listed.is_file():
            return _read(catalog, listed, spelled(listed), "")
        case _ if manifest.is_file():
            return _read(catalog, manifest, word, "")
        case (_, *_), _ if Maps.recognized(maps):
            name = f"{folder.parent.name}/{folder.name}"
            return (Maps.of(folder, maps, catalog.width).map(lambda held: Subject(name=name, word=word, source=held, medium=Medium.MATERIAL, reference=held.reference, folder=folder)),)
        case (_, *_), _:
            return (_captured(catalog, Captures(), folder, word),)
        case (), (only,):
            return _folder(catalog, only, word)
        case _:
            kinds = ", ".join(sorted({entry.suffix.lower() for entry in entries if entry.suffix}))
            nothing = Error(Fault.of(Reason.ABSENT, folder, f"It has {kinds}" if kinds else None, member="picture, clip, map set, manifest or list this reads"))
            return tuple(chain.from_iterable(_read(catalog, file, spelled(file), "") for file in sorted(folder.rglob(LIST)) or sorted(folder.rglob("*.json")))) or (nothing,)


def _read(catalog: Catalog, path: Path, word: str, chosen: str, /) -> tuple[Outcome[Subject], ...]:
    """Reads a file that is no picture as JSON."""
    match read_bytes(path):
        case Ok(raw) if raw.lstrip().startswith((b"{", b"[")):
            return _stated(catalog, raw, path, word, chosen)
        case Ok():
            return (Error(Fault.of(Reason.UNREADABLE, path, f"Nothing here reads {path.suffix or 'such a file'}. Export a picture as TIFF, PNG or JPEG")),)
        case Error() as refused:
            return (refused,)


def _stated(catalog: Catalog, raw: bytes, path: Path, word: str, chosen: str, /) -> tuple[Outcome[Subject], ...]:
    """Reads JSON as a list of rows, whose file, or whose folder for a `comparisons.json`, is named by the word a stranger calls them, one row or design, or a manifest."""
    near = msgspec.structs.replace(catalog, folder=path.parent)
    try:
        match msgspec.json.decode(raw):
            case list() as listed:
                rows = msgspec.convert(listed, tuple[Row, ...])
            case _ if chosen:
                return (Error(Fault.of(Reason.ABSENT, path, "It states one thing", member=f"row {chosen}")),)
            case ({"formed": _} | {"candidate": _}) as single:
                row = msgspec.convert(single, Row)
                return (_row(near, row, row.name or path.stem, word),)
            case manifest:
                return (_captured(near, msgspec.convert(manifest, Captures), path, word),)
    except msgspec.DecodeError as error:
        return (Error(Fault.of(Reason.INVALID, path, error)),)
    names = tuple(row.name or Path(row.candidate.partition("#")[0]).stem or f"{at}" for at, row in enumerate(rows, 1))
    repeated, title = tuple(name for name, count in Counter(names).items() if count > 1), path.parent.name if path.name == LIST else path.stem
    picked = tuple((name, msgspec.structs.replace(row, families=row.families | {title})) for name, row in zip(names, rows, strict=True) if chosen in {"", name})
    return (
        *(Error(Fault.of(Reason.INVALID, path, f"{names.count(name)} rows are named {name}")) for name in repeated),
        *(_row(near, row, f"{title}/{name}", f"{word}#{name}").map_error(partial(owned, f"{title}/{name}")) for name, row in picked if name not in repeated),
    ) or (Error(Fault.of(Reason.ABSENT, path, f"Close: {', '.join(close)}" if (close := get_close_matches(chosen, names)) else None, member=chosen or "row")),)


def _row(catalog: Catalog, row: Row, name: str, word: str, /) -> Outcome[Subject]:
    """Forms the subject of a row, its paths starting at the folder of its list."""
    document = msgspec.convert({name: getattr(row, name) for name in Document.__struct_fields__}, Document)
    match row.stages, row.candidate:
        case (_, *_), "":
            subject: Outcome[Subject] = Ok(Subject(name=name, word=word, source=Design(document=document, folder=catalog.folder, library=catalog.library), medium=row.medium or document.medium))
        case (), str(candidate) if candidate:
            subject = msgspec.structs.replace(catalog, medium=row.medium or catalog.medium, width=row.width or catalog.width).subject(candidate)
        case _:
            return Error(Fault.of(Reason.UNMET, "the row", member="either a candidate or the stages of a design"))
    return subject.map(
        lambda held: msgspec.structs.replace(
            held,
            name=name,
            word=word,
            reference=row.reference or held.reference,
            folder=catalog.folder if row.reference else held.folder,
            width=row.width,
            thickness=row.thickness or held.thickness,
            families=held.families | row.families,
            missing=row.missing,
        )
    )


# --- [PICTURES]


def _captured(catalog: Catalog, held: Captures, path: Path, word: str, /) -> Outcome[Subject]:
    """Completes a manifest by what the names and headers of its pictures say, loose pictures being a manifest that says nothing."""
    folder, name = path if path.is_dir() else path.parent, held.name or f"{path.parent.name}/{path.name}"

    def subject(readings: tuple[Reading, ...], /) -> Subject:
        rows = metered(readings)
        aside = tuple(Path(reading.capture.file).name for _, *others in rows for reading in others)
        origin = held.provenance.filled(*(row[0].origin for row in rows))
        source = msgspec.structs.replace(
            held,
            name=name,
            medium=held.medium or catalog.medium,
            provenance=msgspec.structs.replace(
                origin,
                specimen=origin.specimen or name,
                input=origin.input or f"{path.parent.name}/{path.name}",
                settings={**origin.settings, **({"exposures": f"metered, with {', '.join(aside)} set aside"} if aside else {})},
            ),
            captures=tuple(row[0].capture for row in rows),
        )
        thickness = next((capture.thickness for capture in source.captures if capture.thickness is not None), None)
        return Subject(name=name, word=word, source=source, medium=source.medium, reference=held.reference, folder=folder, thickness=thickness, families=held.families, anchor=held.anchor)

    rows = held.captures or (Capture(file="*"),)
    apart = frozenset((folder / row.file).resolve() for row in rows)
    return accumulated(described(capture, catalog.cache, width=catalog.width) for row in rows for capture in _spread(catalog, row, folder, apart)).map(subject)


def _spread(catalog: Catalog, row: Capture, folder: Path, apart: frozenset[Path], /) -> tuple[Capture, ...]:
    """Finds the pictures of a row, a pattern standing for all that no other row names, and reads what their names tell and the row does not.

    Numbered pictures of a pattern are the moments of a clip where a rate plays them. Any other name can tell a
    view of the medium and what it is shown in, as in `hand-raking.jpg`.

    Returns:
        One capture for each picture, or the row by its path where it names none.
    """
    card = None if row.card is None or not row.card.file else msgspec.structs.replace(row.card, file=str((folder / row.card.file).resolve()))
    stated = msgspec.structs.replace(row, card=card or row.card)
    found = () if (folder / row.file).exists() else tuple(file for file in _pictures(folder.glob(row.file)) if file not in apart)
    numbers = tuple(int(digits[-1]) for file in found if file.suffix.lower() not in Clip.suffixes and (digits := re.findall(r"\d+", file.stem)))
    rate = row.rate or catalog.rate
    shown = {
        "-".join(filter(None, (view, condition))): (view, condition)
        for view in (() if catalog.medium is None or row.view is not None else catalog.medium.views)
        for condition in view.shot.conditions or (None,)
    }

    def named(file: Path, /) -> Capture:
        match shown.get(re.sub(r"-(place)?\d+$", "", re.sub(r"[\s_]+", "-", file.stem.casefold()))):
            case None:
                return msgspec.structs.replace(stated, file=str(file))
            case view, condition:
                return msgspec.structs.replace(
                    stated,
                    file=str(file),
                    view=view,
                    light=stated.light or (condition if isinstance(condition, Light) else None),
                    channel=stated.channel or (condition if isinstance(condition, Channel) else None),
                    setting=stated.setting or (condition if type(condition) is str else ""),
                )

    match found:
        case (_, _, *_) if rate is not None and len(numbers) == len(found) and len({re.sub(r"\d+(?!.*\d)", "", file.stem) for file in found}) == 1:
            return tuple(msgspec.structs.replace(stated, file=str(file), index=number - numbers[0], rate=rate) for file, number in zip(found, numbers, strict=True))
        case _:
            return tuple(map(named, found or ((folder / row.file).resolve(),)))


# --- [WORDS]


def measure(text: str, /) -> Outcome[float | Ruler | None]:
    """Reads the size a word states of its picture: meters across, the resolution of a scan, or two pixels and the meters between them."""
    pixel, size = r"\d*\.?\d+", r"(?=[\d.]*[1-9])\d*\.?\d+"
    stated = re.fullmatch(rf"(?P<meters>{size})m?|(?P<density>{size})dpi|(?P<ends>{pixel}(?:,{pixel}){{3}})=(?P<between>{size})m?", text.replace(" ", ""))
    match {} if stated is None else stated.groupdict():
        case _ if not text:
            return Ok(None)
        case {"meters": str(meters)}:
            return Ok(float(meters))
        case {"density": str(density)}:
            return Ok(Ruler(ends=((0.0, 0.0), (float(density), 0.0)), meters=INCH))
        case {"ends": str(ends), "between": str(between)}:
            left, top, right, bottom = map(float, ends.split(","))
            return catch(Ruler, exception=ValueError)(ends=((left, top), (right, bottom)), meters=float(between)).map_error(partial(Fault.of, Reason.INVALID, f"#{text}"))
        case _:
            return Error(Fault.of(Reason.OUTSIDE, "#", text, member="0.8 for meters across, 600dpi for a scan or 812,1040,3120,1052=0.3 for two pixels and the meters between them"))


def spelled(path: Path, /) -> str:
    """Spells a path from the home folder where it lies below it, so another machine finds it too."""
    home = Path.home().resolve()
    return f"~/{path.relative_to(home)}" if path.is_relative_to(home) else str(path)


def owned(name: str, faults: Faults, /) -> Faults:
    """Says which subject some faults keep out, once for each."""
    first, *rest = (fault if fault.subject.partition(": ")[0] == name else msgspec.structs.replace(fault, subject=f"{name}: {fault.subject}") for fault in faults)
    return first, *rest


def _pictures(files: Iterable[Path], /) -> tuple[Path, ...]:
    """Pictures and clips in the order a person counts them, `10` behind `9`, without the raw file or HEIC a camera wrote beside another still of one name."""
    shown = tuple(file for file in files if file.suffix.lower() in PICTURES and not file.name.startswith("."))
    stills = frozenset(file.stem for file in shown if file.suffix.lower() in STILLS)

    def counted(file: Path, /) -> tuple[tuple[tuple[bool, int, str], ...], str]:
        return tuple((part.isdecimal(), int(part) if part.isdecimal() else 0, part) for part in words(file.stem)), file.name

    return tuple(sorted((file for file in shown if file.suffix.lower() not in SUFFIXES or file.stem not in stills), key=counted))
