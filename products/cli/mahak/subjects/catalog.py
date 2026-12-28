"""What a word names: the place it leads to, the kind of thing that lies there, and what a list or a manifest states of it."""

from collections.abc import Callable
import copy
from functools import partial
from itertools import chain, starmap
from pathlib import Path
from typing import Final

from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.bindings.listing import named
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Capture, captured, MANIFEST, pictured, pictures
from rasm.mahak.subjects.designs import Design, Document
from rasm.mahak.subjects.maps import mapped
from rasm.mahak.subjects.sources import Anchor, Lookup, Place, Provenance, spelled, Subject
from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.records.fields import Positive
from rasm.records.files import read_bytes
from rasm.records.iterables import grouped
from rasm.records.structs import layered

# --- [VALUES] ---------------------------------------------------------------------------

LIST: Final = "comparisons.json"

# --- [TYPES] ----------------------------------------------------------------------------


class Entry(Document, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """One thing as a file states it, a row of a comparison list or the whole of a manifest, with what it stands beside.

    The thing is a `candidate` by its word, a design by its stages or, without either, the pictures its `captures` name
    from an origin they share, every one beside the file where it names none. Paths start at the folder of the
    file. `width` is the meters both sides span, whatever a supplier or a camera says of them, `thickness` the meters
    light from behind crosses in the thing, `families` more names that count as recognizing it and `missing` what it
    cannot show yet.
    """

    name: str = ""
    medium: Medium | None = None
    candidate: str = ""
    provenance: Provenance = Provenance()
    captures: tuple[Capture, ...] = ()
    reference: str = ""
    width: Positive | None = None
    thickness: Positive | None = None
    families: frozenset[str] = frozenset()
    anchor: Anchor | None = None
    missing: str = ""


class Catalog(Lookup, frozen=True, kw_only=True):
    """What decodes words. The first of the `KINDS` that recognizes a place reads it."""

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
            return self.entries(Ok(word.encode()), Place(path=(self.folder / "design").resolve(), word=word))
        name, said = _parted(self.folder, word)
        match self.found(name), Document.chain(word):
            case Ok(path), _:
                return self.read(Place.of(path, said))
            case Error((Fault(reason=Reason.ABSENT),)), Document() as document if self.presets:
                design = Design(document=document, lookup=self)
                return (Ok(Subject(name=word, word=word, source=design, medium=design.medium)),)
            case Error((Fault(reason=Reason.ABSENT, cause=None) as lost,)), chained:
                needs = (chained is not None, "a material needs --source, the library that forms it"), (not self.library and not Path(name).suffix, "a title needs the --library that holds it")
                return (Error((copy.replace(lost, cause=", and ".join(text for lacks, text in needs if lacks).capitalize() or None),)),)
            case Error() as refused, _:
                return (refused,)

    def subject(self, word: str, /) -> Outcome[Subject]:
        """Decodes a word that names one thing."""
        match self.subjects(word):
            case (only,):
                return only
            case several:
                return Error(Fault.of(Reason.OUTSIDE, word, f"{len(several)} subjects", member="one subject"))

    # --- [PLACES]

    def read(self, place: Place, /) -> tuple[Outcome[Subject], ...]:
        """Reads a place as the first kind that recognizes it."""
        return next(filter(None, (kind(self, place) for kind in KINDS)), ())

    def listed(self, place: Place, /) -> tuple[Outcome[Subject], ...]:
        """Recognizes a folder with a list or a manifest in it, or a file that is no picture."""
        alone = place.path.is_file() and not pictures(place.files)
        files = place.files if alone else tuple(filter(Path.is_file, (place.path / name for name in (LIST, MANIFEST))))
        return self.entries(read_bytes(files[0]), copy.replace(place, path=files[0])) if files else ()

    def nested(self, place: Place, /) -> tuple[Outcome[Subject], ...]:
        """Takes a folder nothing else recognizes for the only one in it, or for the lists below it."""
        folders, kinds = tuple(filter(Path.is_dir, place.files)), sorted({file.suffix.lower() for file in place.files} - {""})
        inner = folders if len(folders) == 1 else sorted(place.path.rglob(LIST)) or sorted(place.path.rglob("*.json"))
        has = (folders, f"Each folder in it is a word of its own: {', '.join(map(spelled, folders))}"), (kinds, f"It has {', '.join(kinds)}")
        nothing = Fault.of(Reason.ABSENT, place.path, next((text for held, text in has if held), None), member="picture, clip, map set, manifest or list this reads")
        return tuple(chain.from_iterable(self.read(Place.of(path, place.said)) for path in inner)) or (Error(nothing),)

    # --- [ENTRIES]

    def entries(self, content: Outcome[bytes], place: Place, /) -> tuple[Outcome[Subject], ...]:
        """Reads the one entry a file holds, or of a list the row its `said` names and else all of them. Rows are called by the file, a list or manifest of the usual name by its folder."""
        path, near = place.path, copy.replace(self, folder=place.path.parent)
        title, (chosen, _, said) = path.parent.name if path.name in {LIST, MANIFEST} else path.stem, place.said.partition("#")

        def decoded(raw: bytes, /) -> Outcome[tuple[Entry, ...] | Entry]:
            match raw.lstrip()[:1]:
                case b"{" | b"[":
                    return catch(msgspec.json.Decoder(tuple[Entry, ...] | Entry).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, path))
                case _:
                    return Error(Fault.of(Reason.UNREADABLE, path, f"Nothing here reads {path.suffix or 'such a file'}. Export a picture as TIFF, PNG or JPEG"))

        def only(name: str, rows: tuple[Entry, ...], /) -> Outcome[Subject]:
            match rows:
                case (row,):
                    called = copy.replace(place, word=f"{spelled(path)}#{place.said or name}", said=said)
                    return near.entered(copy.replace(row, families=row.families | {title}), f"{title}/{name}", called).map_error(partial(owned, f"{title}/{name}"))
                case _:
                    return Error(Fault.of(Reason.INVALID, path, f"{len(rows)} rows are named {name}"))

        def read(held: tuple[Entry, ...] | Entry, /) -> tuple[Outcome[Subject], ...]:
            match held:
                case Entry():
                    return (near.entered(held, held.name or title, place),)
                case ():
                    return (Error(Fault.of(Reason.ABSENT, path, member="row")),)
                case _:
                    rows = grouped((row.name or Path(row.candidate.partition("#")[0]).stem or f"{at}", row) for at, row in enumerate(held, 1))
                    return (named(rows, chosen, path).bind(partial(only, chosen)),) if chosen else tuple(starmap(only, rows.items()))

        return content.bind(decoded).map(read).default_with(lambda faults: (Error(faults),))

    def entered(self, entry: Entry, name: str, place: Place, /) -> Outcome[Subject]:
        """Reads the thing an entry states, and lays all else it states over what the thing says of itself. What is said of a design is the variant to take, which its name then holds."""
        near = copy.replace(self, medium=entry.medium or self.medium, width=entry.width or self.width)
        match entry:
            case Entry(candidate="", stages=()):
                origin, variant = Capture(provenance=layered(entry.provenance, Provenance(specimen=entry.name))), ""
                found = captured(near, place, tuple(row.over(origin) for row in entry.captures or (Capture(),)))
            case Entry(candidate="", captures=()):
                variant, chosen = place.said, entry.variant(place.said) if place.said else Ok(entry)
                designs = chosen.map(lambda own: Design(document=Document(**{part: getattr(own, part) for part in Document.__struct_fields__}), lookup=self))
                found = designs.map(lambda design: place.subject(design, medium=design.medium))
            case Entry(stages=(), captures=()):
                variant, found = place.said, near.subject("#".join(filter(None, (entry.candidate, place.said))))
            case _:
                return Error(Fault.of(Reason.UNMET, "the row", member="either a candidate, captures or the stages of a design"))

        def stated(held: Subject, /) -> Subject:
            called = "-".join(filter(None, (name, variant)))
            return layered(Subject(name=called, word=place.word, source=held.source, folder=self.folder if entry.reference else held.folder), entry, held)

        return found.map(stated)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _parted(folder: Path, word: str, /) -> tuple[str, str]:
    """Parts a word from what stands behind its `#`, unless a file has all of it for its name."""
    name, _, said = word.partition("#")
    return (word, "") if (folder / Path(word).expanduser()).exists() else (name, said)


def lasting(word: str, /) -> str:
    """Spells a word that names a file so that it names it from any folder, with what stands behind it."""
    name, said = _parted(Path(), word)
    path = Path(name).expanduser()
    return "#".join(filter(None, (spelled(path.resolve()), said))) if path.exists() else word


def owned(name: str, faults: Faults, /) -> Faults:
    """Says which subject some faults keep out, once for each."""
    first, *rest = (fault if fault.subject.partition(": ")[0] == name else copy.replace(fault, subject=f"{name}: {fault.subject}") for fault in faults)
    return first, *rest


# --- [COMPOSITION] ----------------------------------------------------------------------

KINDS: Final[tuple[Callable[[Catalog, Place], tuple[Outcome[Subject], ...]], ...]] = (Catalog.listed, mapped, pictured, Catalog.nested)
