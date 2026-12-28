"""What a word names: the place it leads to, and the kind of thing that lies there."""

from collections.abc import Callable, Mapping
import copy
from functools import partial
from itertools import chain, starmap
from pathlib import Path
import re
from typing import Final

from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.mahak.rendering.prints import Edition, Print
from rasm.mahak.rendering.shaders import Shaders
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Capture, captured, MANIFEST, pictured, pictures
from rasm.mahak.subjects.designs import Entry, Material, STAGES
from rasm.mahak.subjects.maps import mapped, SUPPLIED
from rasm.mahak.subjects.sources import Lookup, Place, Provenance, spelled, Subject
from rasm.records.faults import converted_value, Fault, Faults, keyed, named, Outcome, Reason
from rasm.records.files import read_bytes
from rasm.records.iterables import grouped
from rasm.records.structs import layered
from rasm.textures.materials.designs import Design, Variant
from rasm.textures.materials.library import MaterialLibrary

# --- [VALUES] ---------------------------------------------------------------------------

LIST: Final = "comparisons.json"

# --- [TYPES] ----------------------------------------------------------------------------


class Catalog(Lookup, frozen=True, kw_only=True):
    """What decodes words. The first of the `KINDS` that recognizes a place reads it."""

    materials: Callable[[], Outcome[MaterialLibrary]]
    press: Callable[[], Outcome[Shaders]]

    def subjects(self, word: str, /) -> tuple[Outcome[Subject], ...]:
        """Decodes a word into the subjects it names, each with its own faults, so that a list keeps the rows that read.

        A word is a picture or clip, a folder with the pictures or maps of one thing, a list, manifest or design in JSON, a
        title of the library, or finished materials and stages with a preset. Behind a `#` stands a row of a list,
        a variant of a design, or what a person knows of the pictures, as `told` reads it.

        Returns:
            One outcome per subject, or the fault of a file that cannot be read or a word that names nothing.
        """
        if word.lstrip().startswith(("{", "[")):
            return self.entries(Ok(word.encode()), Place(path=(self.folder / "design").resolve(), word=word))
        name, said = _parted(self.folder, word)
        match self.found(name):
            case Ok(path):
                return self.read(Place.of(path, said.removeprefix("#")))
            case Error((Fault(reason=Reason.ABSENT) as lost,)):
                hinted = copy.replace(lost, cause=lost.cause or (None if self.library or Path(name).suffix else "A title needs the --library that holds it"))
                if re.fullmatch(r"[\w-]+(?:/[\w-]+)?(?:\s*\+\s*[\w-]+(?:/[\w-]+)?)*", name) is None:
                    return (Error((hinted,)),)
                laid = self.entered({"formed": tuple(map(_stage, name.split("+")))}, name, Place(path=self.folder, word=word, said=said.removeprefix("#")))
                return (laid.map_error(lambda refused: (hinted, *refused)),)
            case Error() as refused:
                return (refused,)

    def subject(self, word: str, /) -> Outcome[Subject]:
        """Decodes a word that names one thing."""
        match self.subjects(word):
            case (only,):
                return only
            case several:
                return Error(Fault.of(Reason.OUTSIDE, word, f"{len(several)} subjects", member="one subject"))

    def read(self, place: Place, /) -> tuple[Outcome[Subject], ...]:
        """Reads a place as the first kind that recognizes it."""
        return next(filter(None, (kind(self, place) for kind in KINDS)), ())

    def listed(self, place: Place, /) -> tuple[Outcome[Subject], ...]:
        """Recognizes a folder with a list or a manifest in it, or a file that is no picture."""
        if place.path.suffix.lower() == ".wif":
            return (copy.replace(self, folder=place.path.parent).material(place.path, place).map(lambda subject: copy.replace(subject, name=place.path.stem)),)
        documents = (path for path in (place.path, place.path / LIST, place.path / MANIFEST) if path.is_file() and not pictures((path,)))
        return next((self.entries(read_bytes(path), copy.replace(place, path=path)) for path in documents), ())

    def nested(self, place: Place, /) -> tuple[Outcome[Subject], ...]:
        """Takes a folder nothing else recognizes for the lists in it, else for the only folder in it, else for the documents below it."""
        folders, kinds = tuple(filter(Path.is_dir, place.files)), sorted({file.suffix.lower() for file in place.files} - {""})
        documents = tuple(file for file in sorted(place.path.rglob("*.json")) if file.name != SUPPLIED)
        lists, beside = tuple(file for file in documents if file.name == LIST), tuple(file for file in documents if file.parent == place.path)
        inner = lists or beside or (folders if len(folders) == 1 else documents)
        has = (folders, f"Each folder in it is a word of its own: {', '.join(map(spelled, folders))}"), (kinds, f"It has {', '.join(kinds)}")
        nothing = Fault.of(Reason.ABSENT, place.path, next((text for held, text in has if held), None), member="picture, clip, map set, manifest or list this reads")
        return tuple(chain.from_iterable(self.read(Place.of(path, place.said)) for path in inner)) or (Error(nothing),)

    def entries(self, content: Outcome[bytes], place: Place, /) -> tuple[Outcome[Subject], ...]:
        """Reads the entry a file holds, or of a list the row its `said` names and else all of them. Files of a usual name are called by their folder."""
        path, near = place.path, copy.replace(self, folder=place.path.parent)
        title, (chosen, _, said) = path.parent.name if path.name in {LIST, MANIFEST} else path.stem, place.said.partition("#")

        def decoded(raw: bytes, /) -> Outcome[tuple[dict[str, object], ...] | dict[str, object]]:
            if raw.lstrip()[:1] not in {b"{", b"["}:
                return Error(Fault.of(Reason.UNREADABLE, path, f"Nothing here reads {path.suffix or 'such a file'}. Export a picture as TIFF, PNG or JPEG"))
            return catch(msgspec.json.Decoder(tuple[dict[str, object], ...] | dict[str, object]).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, path))

        def only(name: str, rows: tuple[dict[str, object], ...], /) -> Outcome[Subject]:
            if len(rows) != 1:
                return Error(Fault.of(Reason.INVALID, path, f"{len(rows)} rows are named {name}"))
            called = copy.replace(place, word=f"{spelled(path)}#{place.said or name}", said=said)
            return near.entered(rows[0], f"{title}/{name}", called, title).map_error(partial(owned, f"{title}/{name}"))

        def read(held: tuple[dict[str, object], ...] | dict[str, object], /) -> tuple[Outcome[Subject], ...]:
            match held:
                case dict():
                    return (near.entered(held, str(held.get("name") or title), place),)
                case ():
                    return (Error(Fault.of(Reason.ABSENT, path, member="row")),)
                case several:
                    rows = grouped((str(row.get("name") or Path(str(row.get("candidate", "")).partition("#")[0]).stem or at), row) for at, row in enumerate(several, 1))
                    return (named(path, chosen, rows).bind(partial(only, chosen)),) if chosen else tuple(starmap(only, rows.items()))

        return content.bind(decoded).map(read).default_with(lambda faults: (Error(faults),))

    def entered(self, row: Mapping[str, object], name: str, place: Place, family: str = "", /) -> Outcome[Subject]:
        """Reads a row. What it states beside the fields of an entry is a design, which a press or the material library reads."""
        own = {key: value for key, value in row.items() if key in Entry.__struct_fields__}
        design = {key: value for key, value in row.items() if key not in own}
        formed = not design.keys().isdisjoint(STAGES)
        if design and not formed:
            return Error(Fault.of(Reason.OUTSIDE, name, ", ".join(design), member=f"{', '.join((*Entry.__struct_fields__, *STAGES))} or what else a design holds"))

        def read(entry: Entry, /) -> Outcome[Subject]:
            near = copy.replace(self, medium=entry.medium or self.medium, width=entry.width or self.width, provenance=layered(self.provenance, entry.provenance))
            variant = place.said
            match entry:
                case Entry(candidate="", captures=()) if formed and near.provenance != Provenance():
                    return Error(Fault.of(Reason.OUTSIDE, name, "a `provenance`, which Mahak states itself once it draws them", member="the stages of a design alone"))
                case Entry(candidate="", captures=()) if formed:
                    found = self.designed({**design, **({"source": entry.source} if entry.source else {})}, place)
                case Entry(candidate="") if not formed and (entry.captures or not family):
                    called = copy.replace(near, provenance=layered(near.provenance, Provenance(specimen=entry.name)))
                    found, variant = captured(called, place, entry.captures or (Capture(),)), ""
                case Entry(captures=()) if entry.candidate and not formed:
                    found = near.subject("#".join(filter(None, (entry.candidate, variant))))
                case _:
                    return Error(Fault.of(Reason.UNMET, name, member="either a candidate, captures or the stages of a design"))
            title, families = "-".join(filter(None, (name, variant))), frozenset(filter(None, (family,)))
            return found.map(lambda held: layered(Subject(name=title, word=place.word, source=held.source, folder=self.folder if entry.reference else held.folder, families=families), entry, held))

        return converted_value(Entry, name, own).bind(read)

    def designed(self, document: Mapping[str, object], place: Place, /) -> Outcome[Subject]:
        """Sends a press its edition and all other designs to the material library."""
        stages = (stage for key in STAGES if isinstance(rows := document.get(key), (list, tuple)) for stage in rows)
        if any(isinstance(stage, Mapping) and stage.get("stage") == "print" for stage in stages):
            edition = converted_value(Edition, place.word, document)
            chosen = edition.bind(lambda held: held.sheet(place.said)) if place.said else edition
            return chosen.map(lambda held: Subject(word=place.word, source=Print(document=held, lookup=self, press=self.press), medium=Medium.PRINT))
        return self.material(document, place)

    def material(self, document: Path | Mapping[str, object], place: Place, /) -> Outcome[Subject]:
        """Reads a design by the same library that forms it, in the variant a word names or else in every one the row states. Those a preset brings along stay with it."""
        row = {} if isinstance(document, Path) else document
        variants = {str(name): edits for name, edits in held.items()} if isinstance(held := row.get("variants"), Mapping) else {}

        def piece(library: MaterialLibrary, name: str, /) -> Outcome[tuple[str, Design]]:
            own = {**row, "variants": {name: variants[name]}} if name in variants else document
            written = own.name if isinstance(own, Path) else msgspec.json.encode({**own, **({"variant": name} if name else {})}).decode()
            read = Design.read(library, own, folder=self.folder)
            return (read.bind(lambda design: design.edited({"": Variant(name)})) if name else read).map(lambda design: (written, design))

        names = {name: name for name in variants} if variants and not place.said else {"": place.said}
        pieces = self.materials().bind(lambda library: keyed((title, piece(library, name)) for title, name in names.items()))
        return pieces.map(lambda held: Subject(word=place.word, source=Material(held, self), medium=Medium.MATERIAL))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _stage(word: str, /) -> Mapping[str, str]:
    name, _, preset = word.strip().partition("/")
    if preset:
        return {"stage": name if name.startswith("material_") else f"material_{name}", "base": preset}
    return {"stage": name} if name.startswith("material_") else {"chain": name}


def _there(path: Path, /) -> bool:
    """Whether something lies at a path. No file has a name as long as a design in JSON, which the system refuses to look up."""
    return catch(Path.exists, exception=OSError)(path).default_value(value=False)


def _parted(folder: Path, word: str, mark: str = "#", /) -> tuple[str, str]:
    """Parts the name in a word from the rest: at the last mark a path ends before, as a file can hold one in its name, else at the first."""
    ends = tuple((word[: found.start()], word[found.start() :]) for found in re.finditer(rf"{mark}|\Z", word))
    return next((parts for parts in reversed(ends) if _there(folder / Path(parts[0]).expanduser())), ends[0])


def lasting(word: str, /) -> str:
    """Spells a word that names a file so that it names it from any folder, with what stands behind it or, as in `noon.exr:60`, the side a sky is turned to."""
    name, rest = _parted(Path(), word, r"#|:(?=-?\d{1,3}\Z)")
    path = Path(name).expanduser()
    return f"{spelled(path.resolve())}{rest}" if _there(path) else word


def owned(name: str, faults: Faults, /) -> Faults:
    """Says which subject some faults keep out, once for each."""
    first, *rest = (fault if fault.subject.partition(": ")[0] == name else copy.replace(fault, subject=f"{name}: {fault.subject}") for fault in faults)
    return first, *rest


# --- [COMPOSITION] ----------------------------------------------------------------------

KINDS: Final[tuple[Callable[[Catalog, Place], tuple[Outcome[Subject], ...]], ...]] = (Catalog.listed, mapped, pictured, Catalog.nested)
