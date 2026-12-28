"""What a word of the command line names, and what that thing stands beside."""

from collections.abc import Callable
import copy
from difflib import get_close_matches
from functools import partial
from itertools import chain
from pathlib import Path
from typing import Final

from expression import Error, Ok
import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import captured, Captures, MANIFEST, pictured, told
from rasm.mahak.subjects.sources import Lookup, Subject
from rasm.mahak.subjects.surfaces import Design, Document, mapped, shelved, titled
from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.records.fields import Positive
from rasm.records.files import nearest_folder, read_bytes
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

LIST: Final = "comparisons.json"
KINDS: Final[tuple[Callable[[Lookup, Path, tuple[Path, ...], str, str], Outcome[Subject] | None], ...]] = (mapped, pictured)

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


class Catalog(Lookup, frozen=True, kw_only=True):
    """What decodes words. A path is read as the list or manifest it holds, and else by the first of the `KINDS` that recognizes its files."""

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
            return self._stated(Ok(word.encode()), (self.folder / "design").resolve(), word)
        place, _, said = (word, "", "") if (self.folder / Path(word).expanduser()).exists() else word.partition("#")
        match self._placed(place), Document.chain(word) if self.presets else None:
            case Error((Fault(reason=Reason.ABSENT),)), Document() as document:
                called = frozenset(str(stage["chain"]).replace("_", " ") for stage in document.stages if "chain" in stage)
                design = Design(document=document, folder=self.folder, library=self.library)
                return (Ok(Subject(name=word, word=word, source=design, medium=design.medium, families=called)),)
            case Error() as refused, _:
                return (refused,)
            case Ok(path), _:
                return self._read(path, f"{spelled(path)}#{said}" if said else spelled(path), said)

    def subject(self, word: str, /) -> Outcome[Subject]:
        """Decodes a word that names one thing."""
        match self.subjects(word):
            case (only,):
                return only
            case several:
                return Error(Fault.of(Reason.OUTSIDE, word, f"{len(several)} subjects", member="one subject"))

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

    # --- [FILES]

    def _read(self, path: Path, word: str, said: str, /) -> tuple[Outcome[Subject], ...]:
        """Reads the list or manifest of a folder, what a kind of thing recognizes, or a file as JSON. A folder that holds none of these stands for the only folder in it, or for the lists below it."""
        entries = tuple(sorted(entry for entry in path.iterdir() if not entry.name.startswith("."))) if path.is_dir() else (path,)
        document = next((path / name for name in (LIST, MANIFEST) if (path / name).is_file()), None)
        match next(filter(None, (kind(self, path, entries, word, said) for kind in KINDS)), None) if document is None else None, tuple(filter(Path.is_dir, entries)):
            case None, _ if document is not None or path.is_file():
                return self._stated(read_bytes(document or path), document or path, word, said)
            case None, (only,):
                return self._read(only, word, said)
            case None, inner:
                kinds = ", ".join(sorted({entry.suffix.lower() for entry in entries if entry.suffix}))
                has = f"Each folder in it is a word of its own: {', '.join(map(spelled, inner))}" if inner else f"It has {kinds}" if kinds else None
                nothing = Error(Fault.of(Reason.ABSENT, path, has, member="picture, clip, map set, manifest or list this reads"))
                return tuple(chain.from_iterable(self._stated(read_bytes(file), file, spelled(file), said) for file in sorted(path.rglob(LIST)) or sorted(path.rglob("*.json")))) or (nothing,)
            case found, _:
                return (found,)

    def _stated(self, read: Outcome[bytes], path: Path, word: str, said: str = "", /) -> tuple[Outcome[Subject], ...]:
        """Reads a file that is no picture as JSON: a list of rows, whose file, or whose folder for a `comparisons.json`, is named by the word a stranger calls them, one row or design, or a manifest."""
        near = copy.replace(self, folder=path.parent)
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
                    rows, title = msgspec.convert(listed, tuple[Row, ...]), path.parent.name if path.name == LIST else path.stem
                case ({"formed": _} | {"candidate": _}) as single:
                    row = msgspec.convert(single, Row)
                    return (near.formed(row, "-".join(filter(None, (row.name or path.stem, said))), word, said),)
                case manifest:
                    return (told(said).bind(partial(captured, near, path, word, msgspec.convert(manifest, Captures))),)
        except msgspec.DecodeError as error:
            return (Error(Fault.of(Reason.INVALID, path, error)),)
        chosen, _, variant = said.partition("#")
        named = grouped((row.name or Path(row.candidate.partition("#")[0]).stem or f"{at}", row) for at, row in enumerate(rows, 1))

        def only(name: str, same: tuple[Row, ...], /) -> Outcome[Subject]:
            if len(same) > 1:
                return Error(Fault.of(Reason.INVALID, path, f"{len(same)} rows are named {name}"))
            called = "-".join(filter(None, (f"{title}/{name}", variant)))
            return near.formed(copy.replace(same[0], families=same[0].families | {title}), called, f"{spelled(path)}#{said or name}", variant).map_error(partial(owned, called))

        found = tuple(only(name, same) for name, same in named.items() if chosen in {"", name})
        return found or (Error(Fault.of(Reason.ABSENT, path, f"Close: {', '.join(close)}" if (close := get_close_matches(chosen, named)) else None, member=chosen or "row")),)

    def formed(self, stated: Row, name: str, word: str, variant: str, /) -> Outcome[Subject]:
        """Forms the subject of a row, or of one variant of its design, its paths starting at the folder of its list."""

        def formed(row: Row, /) -> Outcome[Subject]:
            match row.stages, row.candidate:
                case (_, *_), "":
                    document = msgspec.convert({part: getattr(row, part) for part in Document.__struct_fields__}, Document)
                    design = Design(document=document, folder=self.folder, library=self.library)
                    return Ok(Subject(name=name, word=word, source=design, medium=row.medium or design.medium))
                case (), str(candidate) if candidate:
                    return copy.replace(self, medium=row.medium or self.medium, width=row.width or self.width).subject(candidate)
                case _:
                    return Error(Fault.of(Reason.UNMET, "the row", member="either a candidate or the stages of a design"))

        def whole(held: Subject, /) -> Subject:
            reference, folder = (stated.reference, self.folder) if stated.reference else (held.reference, held.folder)
            thickness, families = stated.thickness or held.thickness, held.families | stated.families
            return copy.replace(held, name=name, word=word, reference=reference, folder=folder, width=stated.width, thickness=thickness, families=families, missing=stated.missing)

        return (stated.variant(variant) if variant else Ok(stated)).bind(formed).map(whole)


# --- [OPERATIONS] -----------------------------------------------------------------------


def spelled(path: Path, /) -> str:
    """Spells a path from the home folder where it lies below it, so another machine finds it too."""
    home = Path.home().resolve()
    return f"~/{path.relative_to(home)}" if path.is_relative_to(home) else str(path)


def owned(name: str, faults: Faults, /) -> Faults:
    """Says which subject some faults keep out, once for each."""
    first, *rest = (fault if fault.subject.partition(": ")[0] == name else copy.replace(fault, subject=f"{name}: {fault.subject}") for fault in faults)
    return first, *rest
