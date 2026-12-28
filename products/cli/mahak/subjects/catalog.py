"""What a word names: the place it leads to, and the kind of thing that lies there."""

from collections.abc import Callable
import copy
from functools import partial
from itertools import chain, starmap
from pathlib import Path
import re
from typing import Final

from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Capture, captured, MANIFEST, pictured, pictures
from rasm.mahak.subjects.designs import Design, Entry
from rasm.mahak.subjects.maps import mapped, SUPPLIED
from rasm.mahak.subjects.sources import Lookup, Place, Provenance, spelled, Subject
from rasm.records.faults import Fault, Faults, named, Outcome, Reason
from rasm.records.files import read_bytes
from rasm.records.iterables import grouped
from rasm.records.structs import layered

# --- [VALUES] ---------------------------------------------------------------------------

LIST: Final = "comparisons.json"

# --- [TYPES] ----------------------------------------------------------------------------


class Catalog(Lookup, frozen=True, kw_only=True):
    """What decodes words. The first of the `KINDS` that recognizes a place reads it."""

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
        match self.found(name), Entry.chain(word):
            case Ok(path), _:
                return self.read(Place.of(path, said.removeprefix("#")))
            case Error((Fault(reason=Reason.ABSENT),)), Entry() as chained if self.presets:
                return (self.entered(chained, word, Place(path=self.folder, word=word)),)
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

    def read(self, place: Place, /) -> tuple[Outcome[Subject], ...]:
        """Reads a place as the first kind that recognizes it."""
        return next(filter(None, (kind(self, place) for kind in KINDS)), ())

    def listed(self, place: Place, /) -> tuple[Outcome[Subject], ...]:
        """Recognizes a folder with a list or a manifest in it, or a file that is no picture."""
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

        def decoded(raw: bytes, /) -> Outcome[tuple[Entry, ...] | Entry]:
            if raw.lstrip()[:1] not in {b"{", b"["}:
                return Error(Fault.of(Reason.UNREADABLE, path, f"Nothing here reads {path.suffix or 'such a file'}. Export a picture as TIFF, PNG or JPEG"))
            return catch(msgspec.json.Decoder(tuple[Entry, ...] | Entry).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, path))

        def only(name: str, rows: tuple[Entry, ...], /) -> Outcome[Subject]:
            match rows:
                case (Entry(candidate="", captures=(), stages=()),):
                    return Error(Fault.of(Reason.UNMET, f"{title}/{name}", member="either a candidate, captures or the stages of a design"))
                case (row,):
                    called = copy.replace(place, word=f"{spelled(path)}#{place.said or name}", said=said)
                    return near.entered(copy.replace(row, families=row.families | {title}), f"{title}/{name}", called).map_error(partial(owned, f"{title}/{name}"))
                case several:
                    return Error(Fault.of(Reason.INVALID, path, f"{len(several)} rows are named {name}"))

        def read(held: tuple[Entry, ...] | Entry, /) -> tuple[Outcome[Subject], ...]:
            match held:
                case Entry():
                    return (near.entered(held, held.name or title, place),)
                case ():
                    return (Error(Fault.of(Reason.ABSENT, path, member="row")),)
                case several:
                    rows = grouped((row.name or Path(row.candidate.partition("#")[0]).stem or f"{at}", row) for at, row in enumerate(several, 1))
                    return (named(path, chosen, rows).bind(partial(only, chosen)),) if chosen else tuple(starmap(only, rows.items()))

        return content.bind(decoded).map(read).default_with(lambda faults: (Error(faults),))

    def entered(self, entry: Entry, name: str, place: Place, /) -> Outcome[Subject]:
        """Reads the thing an entry states, and lays all else it states over what the thing says of itself."""
        near = copy.replace(self, medium=entry.medium or self.medium, width=entry.width or self.width, provenance=layered(self.provenance, entry.provenance))
        variant = place.said
        match entry:
            case Entry(candidate="", stages=()):
                called = copy.replace(near, provenance=layered(near.provenance, Provenance(specimen=entry.name)))
                found, variant = captured(called, place, entry.captures or (Capture(),)), ""
            case Entry(candidate="", captures=()) if near.provenance != Provenance():
                return Error(Fault.of(Reason.OUTSIDE, name, "a `provenance`, which Mahak states itself once it draws them", member="the stages of a design alone"))
            case Entry(candidate="", captures=()):
                own = entry.variant(variant) if variant else Ok(entry)
                designs = own.map(lambda held: Entry(formed=held.formed, weathered=held.weathered, fields=held.fields, chains=held.chains, variants=held.variants, source=held.source))
                found = designs.map(lambda held: Subject(word=place.word, source=Design(document=held, lookup=self), medium=Medium.PRINT if held.printed else Medium.MATERIAL))
            case Entry(stages=(), captures=()):
                found = near.subject("#".join(filter(None, (entry.candidate, variant))))
            case _:
                return Error(Fault.of(Reason.UNMET, "the row", member="either a candidate, captures or the stages of a design"))
        title = "-".join(filter(None, (name, variant)))
        return found.map(lambda held: layered(Subject(name=title, word=place.word, source=held.source, folder=self.folder if entry.reference else held.folder), entry, held))


# --- [OPERATIONS] -----------------------------------------------------------------------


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
