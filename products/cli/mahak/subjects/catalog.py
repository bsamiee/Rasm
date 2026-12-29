"""Subject resolution from paths, library titles, comparison lists, manifests, and design specs."""

from collections.abc import Callable, Iterator, Mapping
import copy
from functools import partial
from itertools import chain, starmap
from pathlib import Path
import re
from typing import Final

from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.mahak.rendering.press import PressSource
from rasm.mahak.rendering.prints import Edition, PrintDesign
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Capture, CAPTURE_MANIFEST, Entry, load_captures, media_files
from rasm.mahak.subjects.designs import DESIGN_STAGES, MaterialDesign
from rasm.mahak.subjects.maps import recognize_maps, SOURCE_MANIFEST
from rasm.mahak.subjects.sources import Lookup, Place, portable_path, Provenance, Subject
from rasm.mahak.views.frames import Side
from rasm.records.faults import converted_value, Fault, Faults, keyed, named, Outcome, Reason
from rasm.records.files import read_with
from rasm.records.iterables import grouped
from rasm.records.structs import layered
from rasm.textures.materials.designs import Design, Reference
from rasm.textures.materials.library import MaterialLibrary

# --- [VALUES] ---------------------------------------------------------------------------

COMPARISON_LIST: Final = "comparisons.json"

# --- [TYPES] ----------------------------------------------------------------------------


class Catalog(Lookup, frozen=True, kw_only=True):
    """Files and library titles take precedence over presets."""

    materials: Callable[[], Outcome[MaterialLibrary]]
    press: Callable[[], Outcome[PressSource]]

    def resolve_all(self, word: str, /) -> tuple[Outcome[Subject], ...]:
        """Resolves a specifier (path, title, JSON, list, or preset chain) into one outcome per subject."""
        if word.lstrip().startswith(("{", "[")):
            return _entries(self, Ok(word.encode()), Place(path=(self.folder / "design").resolve(), word=word))
        name, _, said = word.partition("#")
        name, said = next(((path, rest.removeprefix("#")) for path, rest in _local_paths(self.folder, word)), (name, said))
        match self.locate(name):
            case Ok(path):
                return _recognize(self, Place.from_path(path, said))
            case Error((Fault(reason=Reason.ABSENT) as lost,)):
                hinted = lost if lost.cause or self.library or Path(name).suffix else copy.replace(lost, cause="A title needs the --library that holds it")
                if re.fullmatch(r"[\w-]+(?:/[\w-]+)?(?:\s*\+\s*[\w-]+(?:/[\w-]+)?)*", name) is None:
                    return (Error((hinted,)),)
                laid = _entry(self, {"formed": tuple(map(_stage, name.split("+")))}, name, Place(path=self.folder, word=word, said=said))
                return (laid.map_error(lambda refused: (hinted, *refused)),)
            case Error() as refused:
                return (refused,)

    def resolve(self, word: str, /) -> Outcome[Subject]:
        """Resolves a specifier expected to yield exactly one subject."""
        match self.resolve_all(word):
            case (only,):
                return only
            case several:
                return Error(Fault.of(Reason.OUTSIDE, word, f"{len(several)} subjects", member="one subject"))

    def sides(self, subject: Subject, reference: str | None, /) -> Outcome[tuple[Medium, Mapping[Side, Subject]]]:
        """Resolve a candidate and its optional reference under one shared medium."""
        near = copy.replace(self, medium=subject.medium, width=subject.width or self.width)
        beside: Outcome[Subject | None]
        match reference, subject.reference:
            case str(word), _:
                beside = near.resolve(word)
            case None, "":
                beside = Ok(None)
            case None, word:
                beside = copy.replace(near, folder=subject.folder).resolve(word).map_error(partial(scope_faults, subject.name))

        def paired(other: Subject | None, /) -> Outcome[tuple[Medium, Mapping[Side, Subject]]]:
            shared = subject.medium or (None if other is None else other.medium)
            if shared is None:
                asked = "; ".join(f"`{medium}` for {medium.lead.removeprefix('Judge ').partition(',')[0].rstrip('.')}" for medium in Medium)
                return Error(Fault.of(Reason.UNMET, subject.name, f"Name what both are graded as: {asked}", member="--medium"))
            if other is not None and other.medium not in {None, shared}:
                return Error(Fault.of(Reason.INVALID, subject.name, f"It is a {shared} and its reference a {other.medium}"))
            candidate = Ok(subject) if subject.medium is shared else copy.replace(self, medium=shared).resolve(subject.word)
            return candidate.map(lambda own: (shared, {Side.CANDIDATE: own} if other is None else {Side.CANDIDATE: own, Side.REFERENCE: other}))

        return beside.bind(paired)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _recognize(catalog: Catalog, place: Place, /) -> tuple[Outcome[Subject], ...]:
    if place.path.suffix.lower() == ".wif":
        return (_material(copy.replace(catalog, folder=place.path.parent), place.path, place).map(lambda subject: copy.replace(subject, name=place.path.stem)),)
    manifests = (path for path in (place.path, place.path / COMPARISON_LIST, place.path / CAPTURE_MANIFEST) if path.is_file() and not media_files((path,)))
    if (path := next(manifests, None)) is not None:
        return _entries(catalog, read_with(Path.read_bytes, path), copy.replace(place, path=path))
    if media := media_files(place.files):
        if place.path.is_dir():
            return recognize_maps(catalog, place, media) or (load_captures(catalog, place, (Capture(),)),)
        return (load_captures(catalog, place, (Capture(file=place.path.name),)),)
    folders, kinds = tuple(filter(Path.is_dir, place.files)), sorted({file.suffix.lower() for file in place.files} - {""})
    documents = tuple(file for file in sorted(place.path.rglob("*.json")) if file.name != SOURCE_MANIFEST)
    lists, beside = tuple(file for file in documents if file.name == COMPARISON_LIST), tuple(file for file in documents if file.parent == place.path)
    inner = lists or beside or (folders if len(folders) == 1 else documents)
    has = (folders, f"Each folder in it is a word of its own: {', '.join(map(portable_path, folders))}"), (kinds, f"It has {', '.join(kinds)}")
    nothing = Fault.of(Reason.ABSENT, place.path, next((text for held, text in has if held), None), member="picture, clip, map set, manifest or list this reads")
    return tuple(chain.from_iterable(_recognize(catalog, Place.from_path(path, place.said)) for path in inner)) or (Error(nothing),)


def _entries(catalog: Catalog, content: Outcome[bytes], place: Place, /) -> tuple[Outcome[Subject], ...]:
    path, near = place.path, copy.replace(catalog, folder=place.path.parent)
    title, (chosen, _, said) = path.parent.name if path.name in {COMPARISON_LIST, CAPTURE_MANIFEST} else path.stem, place.said.partition("#")

    def decode(raw: bytes, /) -> Outcome[tuple[dict[str, object], ...] | dict[str, object]]:
        if raw.lstrip()[:1] not in {b"{", b"["}:
            return Error(Fault.of(Reason.UNREADABLE, path, f"Nothing here reads {path.suffix or 'such a file'}. Export a picture as TIFF, PNG or JPEG"))
        return catch(msgspec.json.Decoder(tuple[dict[str, object], ...] | dict[str, object]).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, path))

    def load_row(name: str, rows: tuple[dict[str, object], ...], /) -> Outcome[Subject]:
        if len(rows) != 1:
            return Error(Fault.of(Reason.INVALID, path, f"{len(rows)} rows are named {name}"))
        called = copy.replace(place, word=f"{portable_path(path)}#{place.said or name}", said=said)
        return _entry(near, rows[0], f"{title}/{name}", called, title).map_error(partial(scope_faults, f"{title}/{name}"))

    def dispatch(held: tuple[dict[str, object], ...] | dict[str, object], /) -> tuple[Outcome[Subject], ...]:
        match held:
            case dict():
                return (_entry(near, held, str(held.get("name") or title), place),)
            case ():
                return (Error(Fault.of(Reason.ABSENT, path, member="row")),)
            case several:
                rows = grouped((str(row.get("name") or Path(str(row.get("candidate", "")).partition("#")[0]).stem or at), row) for at, row in enumerate(several, 1))
                return (named(path, chosen, rows).bind(partial(load_row, chosen)),) if chosen else tuple(starmap(load_row, rows.items()))

    return content.bind(decode).map(dispatch).default_with(lambda faults: (Error(faults),))


def _entry(catalog: Catalog, row: Mapping[str, object], name: str, place: Place, family: str = "", /) -> Outcome[Subject]:
    own = {key: value for key, value in row.items() if key in Entry.__struct_fields__}
    design = {key: value for key, value in row.items() if key not in own}
    formed = not design.keys().isdisjoint(DESIGN_STAGES)
    if design and not formed:
        return Error(Fault.of(Reason.OUTSIDE, name, ", ".join(design), member=f"{', '.join((*Entry.__struct_fields__, *DESIGN_STAGES))} or what else a design holds"))

    def build(entry: Entry, /) -> Outcome[Subject]:
        near = copy.replace(catalog, medium=entry.medium or catalog.medium, width=entry.width or catalog.width, provenance=layered(catalog.provenance, entry.provenance))
        variant = place.said
        match entry:
            case Entry(candidate="", captures=()) if formed and near.provenance != Provenance():
                return Error(Fault.of(Reason.OUTSIDE, name, "a `provenance`, which Mahak states itself once it draws them", member="the stages of a design alone"))
            case Entry(candidate="", captures=()) if formed:
                found = _design(catalog, {**design, **({"source": entry.source} if entry.source else {})}, place)
            case Entry(candidate="") if not formed and (entry.captures or not family):
                called = copy.replace(near, provenance=layered(near.provenance, Provenance(specimen=entry.name)))
                found, variant = load_captures(called, place, entry.captures or (Capture(),)), ""
            case Entry(captures=()) if entry.candidate and not formed:
                found = near.resolve("#".join(filter(None, (entry.candidate, variant))))
            case _:
                return Error(Fault.of(Reason.UNMET, name, member="either a candidate, captures or the stages of a design"))
        title, families = "-".join(filter(None, (name, variant))), frozenset(filter(None, (family,)))
        return found.map(lambda held: layered(Subject(name=title, word=place.word, source=held.source, folder=catalog.folder if entry.reference else held.folder, families=families), entry, held))

    return converted_value(Entry, name, own).bind(build)


def _design(catalog: Catalog, document: Mapping[str, object], place: Place, /) -> Outcome[Subject]:
    stages = (stage for key in DESIGN_STAGES if isinstance(rows := document.get(key), (list, tuple)) for stage in rows)
    if any(isinstance(stage, Mapping) and stage.get("stage") == "print" for stage in stages):
        edition = converted_value(Edition, place.word, document)
        chosen = edition.bind(lambda held: held.select_variant(place.said)) if place.said else edition
        return chosen.map(lambda held: Subject(word=place.word, source=PrintDesign(document=held, lookup=catalog, press=catalog.press), medium=Medium.PRINT))
    return _material(catalog, document, place)


def _material(catalog: Catalog, document: Path | Mapping[str, object], place: Place, /) -> Outcome[Subject]:
    row: Mapping[str, object] = {} if isinstance(document, Path) else document
    edits = row.get("variants")
    variants = {str(name): {**row, "variants": {str(name): change}} for name, change in edits.items()} if isinstance(edits, Mapping) else {}

    def load_variant(library: MaterialLibrary, name: str, /) -> Outcome[tuple[str, Design]]:
        own = variants.get(name, document)
        read = Design.read(library, own, folder=catalog.folder)
        chosen = read.bind(lambda design: design.edited({"": Reference("variant", name)})) if name else read
        written = own.name if isinstance(own, Path) else msgspec.json.encode({**own, **({"variant": name} if name else {})}).decode()
        return chosen.map(lambda design: (written, design))

    names = {name: name for name in variants} if variants and not place.said else {"": place.said}
    pieces = catalog.materials().bind(lambda library: keyed((title, load_variant(library, name)) for title, name in names.items()))
    return pieces.map(lambda held: Subject(word=place.word, source=MaterialDesign(held, catalog), medium=Medium.MATERIAL))


def _stage(word: str, /) -> Mapping[str, str]:
    name, _, preset = word.strip().partition("/")
    if preset:
        return {"stage": f"material_{name.removeprefix('material_')}", "base": preset}
    return {"stage": name} if name.startswith("material_") else {"chain": name}


def _local_paths(folder: Path, word: str, mark: str = "#", /) -> Iterator[tuple[str, str]]:
    exists = catch(Path.exists, exception=OSError)
    ends = tuple(found.start() for found in re.finditer(rf"{mark}|\Z", word))
    return ((word[:at], word[at:]) for at in reversed(ends) if exists(folder / Path(word[:at]).expanduser()).default_value(value=False))


def portable_spec(word: str, /) -> str:
    """Only an existing path can absorb a literal `#` or a numeric suffix."""
    paths = _local_paths(Path(), word, r"#|:(?=-?\d{1,3}\Z)")
    return next((f"{portable_path(Path(name).expanduser().resolve())}{rest}" for name, rest in paths), word)


def scope_faults(name: str, faults: Faults, /) -> Faults:
    """Prefixes each fault's subject with `name` unless already prefixed."""
    first, *rest = (fault if fault.subject.partition(": ")[0] == name else copy.replace(fault, subject=f"{name}: {fault.subject}") for fault in faults)
    return first, *rest
