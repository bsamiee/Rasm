"""Subject resolution from paths, library titles, comparison lists, manifests, and design specs."""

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
from rasm.mahak.subjects.captures import Capture, CAPTURE_MANIFEST, Entry, load_captures, media_files, recognize_media
from rasm.mahak.subjects.designs import DESIGN_STAGES, MaterialDesign
from rasm.mahak.subjects.maps import recognize_maps, SOURCE_MANIFEST
from rasm.mahak.subjects.sources import Lookup, Place, portable_path, Provenance, Subject
from rasm.records.faults import converted_value, Fault, Faults, keyed, named, Outcome, Reason
from rasm.records.files import read_bytes
from rasm.records.iterables import grouped
from rasm.records.structs import layered
from rasm.textures.materials.designs import Design, Variant
from rasm.textures.materials.library import MaterialLibrary

# --- [VALUES] ---------------------------------------------------------------------------

COMPARISON_LIST: Final = "comparisons.json"

# --- [TYPES] ----------------------------------------------------------------------------


class Catalog(Lookup, frozen=True, kw_only=True):
    """Resolves user specifiers into subjects using registered recognizers and native design loaders."""

    materials: Callable[[], Outcome[MaterialLibrary]]
    press: Callable[[], Outcome[Shaders]]

    def resolve_all(self, word: str, /) -> tuple[Outcome[Subject], ...]:
        """Resolves a specifier (path, title, JSON, list, or preset chain) into one outcome per subject."""
        if word.lstrip().startswith(("{", "[")):
            return self._load_entries(Ok(word.encode()), Place(path=(self.folder / "design").resolve(), word=word))
        name, said = _split_specifier(self.folder, word)
        match self.locate(name):
            case Ok(path):
                return self._recognize(Place.from_path(path, said.removeprefix("#")))
            case Error((Fault(reason=Reason.ABSENT) as lost,)):
                hinted = copy.replace(lost, cause=lost.cause or (None if self.library or Path(name).suffix else "A title needs the --library that holds it"))
                if re.fullmatch(r"[\w-]+(?:/[\w-]+)?(?:\s*\+\s*[\w-]+(?:/[\w-]+)?)*", name) is None:
                    return (Error((hinted,)),)
                laid = self._load_entry({"formed": tuple(map(_parse_stage_spec, name.split("+")))}, name, Place(path=self.folder, word=word, said=said.removeprefix("#")))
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

    def _recognize(self, place: Place, /) -> tuple[Outcome[Subject], ...]:
        recognizers: tuple[Callable[[Catalog, Place], tuple[Outcome[Subject], ...]], ...] = (Catalog._recognize_document, recognize_maps, recognize_media, Catalog._recognize_folder)
        return next(filter(None, (recognizer(self, place) for recognizer in recognizers)), ())

    def _recognize_document(self, place: Place, /) -> tuple[Outcome[Subject], ...]:
        if place.path.suffix.lower() == ".wif":
            return (copy.replace(self, folder=place.path.parent)._load_material(place.path, place).map(lambda subject: copy.replace(subject, name=place.path.stem)),)
        documents = (path for path in (place.path, place.path / COMPARISON_LIST, place.path / CAPTURE_MANIFEST) if path.is_file() and not media_files((path,)))
        return next((self._load_entries(read_bytes(path), copy.replace(place, path=path)) for path in documents), ())

    def _recognize_folder(self, place: Place, /) -> tuple[Outcome[Subject], ...]:
        folders, kinds = tuple(filter(Path.is_dir, place.files)), sorted({file.suffix.lower() for file in place.files} - {""})
        documents = tuple(file for file in sorted(place.path.rglob("*.json")) if file.name != SOURCE_MANIFEST)
        lists, beside = tuple(file for file in documents if file.name == COMPARISON_LIST), tuple(file for file in documents if file.parent == place.path)
        inner = lists or beside or (folders if len(folders) == 1 else documents)
        has = (folders, f"Each folder in it is a word of its own: {', '.join(map(portable_path, folders))}"), (kinds, f"It has {', '.join(kinds)}")
        nothing = Fault.of(Reason.ABSENT, place.path, next((text for held, text in has if held), None), member="picture, clip, map set, manifest or list this reads")
        return tuple(chain.from_iterable(self._recognize(Place.from_path(path, place.said)) for path in inner)) or (Error(nothing),)

    def _load_entries(self, content: Outcome[bytes], place: Place, /) -> tuple[Outcome[Subject], ...]:
        path, near = place.path, copy.replace(self, folder=place.path.parent)
        title, (chosen, _, said) = path.parent.name if path.name in {COMPARISON_LIST, CAPTURE_MANIFEST} else path.stem, place.said.partition("#")

        def decode(raw: bytes, /) -> Outcome[tuple[dict[str, object], ...] | dict[str, object]]:
            if raw.lstrip()[:1] not in {b"{", b"["}:
                return Error(Fault.of(Reason.UNREADABLE, path, f"Nothing here reads {path.suffix or 'such a file'}. Export a picture as TIFF, PNG or JPEG"))
            return catch(msgspec.json.Decoder(tuple[dict[str, object], ...] | dict[str, object]).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, path))

        def load_row(name: str, rows: tuple[dict[str, object], ...], /) -> Outcome[Subject]:
            if len(rows) != 1:
                return Error(Fault.of(Reason.INVALID, path, f"{len(rows)} rows are named {name}"))
            called = copy.replace(place, word=f"{portable_path(path)}#{place.said or name}", said=said)
            return near._load_entry(rows[0], f"{title}/{name}", called, title).map_error(partial(scope_faults, f"{title}/{name}"))

        def dispatch(held: tuple[dict[str, object], ...] | dict[str, object], /) -> tuple[Outcome[Subject], ...]:
            match held:
                case dict():
                    return (near._load_entry(held, str(held.get("name") or title), place),)
                case ():
                    return (Error(Fault.of(Reason.ABSENT, path, member="row")),)
                case several:
                    rows = grouped((str(row.get("name") or Path(str(row.get("candidate", "")).partition("#")[0]).stem or at), row) for at, row in enumerate(several, 1))
                    return (named(path, chosen, rows).bind(partial(load_row, chosen)),) if chosen else tuple(starmap(load_row, rows.items()))

        return content.bind(decode).map(dispatch).default_with(lambda faults: (Error(faults),))

    def _load_entry(self, row: Mapping[str, object], name: str, place: Place, family: str = "", /) -> Outcome[Subject]:
        own = {key: value for key, value in row.items() if key in Entry.__struct_fields__}
        design = {key: value for key, value in row.items() if key not in own}
        formed = not design.keys().isdisjoint(DESIGN_STAGES)
        if design and not formed:
            return Error(Fault.of(Reason.OUTSIDE, name, ", ".join(design), member=f"{', '.join((*Entry.__struct_fields__, *DESIGN_STAGES))} or what else a design holds"))

        def build(entry: Entry, /) -> Outcome[Subject]:
            near = copy.replace(self, medium=entry.medium or self.medium, width=entry.width or self.width, provenance=layered(self.provenance, entry.provenance))
            variant = place.said
            match entry:
                case Entry(candidate="", captures=()) if formed and near.provenance != Provenance():
                    return Error(Fault.of(Reason.OUTSIDE, name, "a `provenance`, which Mahak states itself once it draws them", member="the stages of a design alone"))
                case Entry(candidate="", captures=()) if formed:
                    found = self._load_design({**design, **({"source": entry.source} if entry.source else {})}, place)
                case Entry(candidate="") if not formed and (entry.captures or not family):
                    called = copy.replace(near, provenance=layered(near.provenance, Provenance(specimen=entry.name)))
                    found, variant = load_captures(called, place, entry.captures or (Capture(),)), ""
                case Entry(captures=()) if entry.candidate and not formed:
                    found = near.resolve("#".join(filter(None, (entry.candidate, variant))))
                case _:
                    return Error(Fault.of(Reason.UNMET, name, member="either a candidate, captures or the stages of a design"))
            title, families = "-".join(filter(None, (name, variant))), frozenset(filter(None, (family,)))
            return found.map(lambda held: layered(Subject(name=title, word=place.word, source=held.source, folder=self.folder if entry.reference else held.folder, families=families), entry, held))

        return converted_value(Entry, name, own).bind(build)

    def _load_design(self, document: Mapping[str, object], place: Place, /) -> Outcome[Subject]:
        stages = (stage for key in DESIGN_STAGES if isinstance(rows := document.get(key), (list, tuple)) for stage in rows)
        if any(isinstance(stage, Mapping) and stage.get("stage") == "print" for stage in stages):
            edition = converted_value(Edition, place.word, document)
            chosen = edition.bind(lambda held: held.sheet(place.said)) if place.said else edition
            return chosen.map(lambda held: Subject(word=place.word, source=Print(document=held, lookup=self, press=self.press), medium=Medium.PRINT))
        return self._load_material(document, place)

    def _load_material(self, document: Path | Mapping[str, object], place: Place, /) -> Outcome[Subject]:
        row = {} if isinstance(document, Path) else document
        variants = {str(name): edits for name, edits in held.items()} if isinstance(held := row.get("variants"), Mapping) else {}

        def load_variant(library: MaterialLibrary, name: str, /) -> Outcome[tuple[str, Design]]:
            own = {**row, "variants": {name: variants[name]}} if name in variants else document
            written = own.name if isinstance(own, Path) else msgspec.json.encode({**own, **({"variant": name} if name else {})}).decode()
            read = Design.read(library, own, folder=self.folder)
            return (read.bind(lambda design: design.edited({"": Variant(name)})) if name else read).map(lambda design: (written, design))

        names = {name: name for name in variants} if variants and not place.said else {"": place.said}
        pieces = self.materials().bind(lambda library: keyed((title, load_variant(library, name)) for title, name in names.items()))
        return pieces.map(lambda held: Subject(word=place.word, source=MaterialDesign(held, self), medium=Medium.MATERIAL))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _parse_stage_spec(word: str, /) -> Mapping[str, str]:
    name, _, preset = word.strip().partition("/")
    if preset:
        return {"stage": name if name.startswith("material_") else f"material_{name}", "base": preset}
    return {"stage": name} if name.startswith("material_") else {"chain": name}


def _path_exists(path: Path, /) -> bool:
    return catch(Path.exists, exception=OSError)(path).default_value(value=False)


def _split_specifier(folder: Path, word: str, mark: str = "#", /) -> tuple[str, str]:
    ends = tuple((word[: found.start()], word[found.start() :]) for found in re.finditer(rf"{mark}|\Z", word))
    return next((parts for parts in reversed(ends) if _path_exists(folder / Path(parts[0]).expanduser())), ends[0])


def portable_spec(word: str, /) -> str:
    """Rewrites a filesystem path inside `word` as a portable path while keeping `#` or `:angle` suffixes."""
    name, rest = _split_specifier(Path(), word, r"#|:(?=-?\d{1,3}\Z)")
    path = Path(name).expanduser()
    return f"{portable_path(path.resolve())}{rest}" if _path_exists(path) else word


def scope_faults(name: str, faults: Faults, /) -> Faults:
    """Prefixes each fault's subject with `name` unless already prefixed."""
    first, *rest = (fault if fault.subject.partition(": ")[0] == name else copy.replace(fault, subject=f"{name}: {fault.subject}") for fault in faults)
    return first, *rest
