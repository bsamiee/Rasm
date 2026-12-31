"""Procedural material designs packaged for drawing workers."""

from collections.abc import Callable, Mapping
from functools import cache
from itertools import chain
from pathlib import Path
from typing import Final

from expression import Error, Ok
import msgspec

from rasm.bindings.library import library_base, library_file
from rasm.mahak.rendering.drawings import Drawing, LIBRARY_STEM
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Lookup, Provenance, Route
from rasm.records.faults import combined, Fault, keyed, Outcome, Reason
from rasm.records.files import atomic_write, copy_files
from rasm.records.hashes import content_hash, file_hash
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import stated

# --- [VALUES] ---------------------------------------------------------------------------

DESIGN_STAGES: Final = ("formed", "weathered")

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialDesign(msgspec.Struct, frozen=True):
    """Material design across its declared variants, with a lookup for referenced image files."""

    pieces: Mapping[str, tuple[str, Design]]
    lookup: Lookup

    @property
    def synonyms(self) -> frozenset[str]:
        """Material family names and chain synonyms that count as recognizing this design."""
        chains = {str(stage["chain"]): design.library.listing.chains for _, design in self.pieces.values() for stage in _design_stages(design) if "chain" in stage}
        return frozenset(word for name, held in chains.items() for word in (name.replace("_", " "), *msgspec.convert(stated(held.get(name), "synonyms") or (), tuple[str, ...])))

    def describe(self, _medium: Medium, /) -> str:
        """Summarizes stages, chains, and variant count."""
        told = dict.fromkeys(" + ".join("/".join(str(stage[key]) for key in ("stage", "base", "chain") if key in stage) for stage in _design_stages(design)) for _, design in self.pieces.values())
        return f"design of {' or '.join(told)}{f' in {len(self.pieces)} variants' if len(self.pieces) > 1 else ''}"

    def load(self, subject: str, /) -> Outcome[Mapping[str, Drawing]]:
        """Each variant keeps its own input and revision in the study."""
        return keyed((name, self._drawing(subject, *piece)) for name, piece in self.pieces.items())

    def _drawing(self, subject: str, written: str, design: Design, /) -> Outcome[Drawing]:
        native, places = design.library.native, {image.place: image.path for image in design.images if image.path}

        def assemble(pictures: Mapping[str, Path], library: tuple[str, Mapping[str, Path]], /) -> Outcome[Drawing]:
            names = {file: f"pictures/{number}{file.suffix}" for number, file in enumerate(dict.fromkeys(pictures.values()))}
            moved = design.edited({place: {"path": names[pictures[path]]} for place, path in places.items()}) if places else Ok(design)
            revision, files = library

            def build(own: Design, content: Mapping[str, bytes], /) -> Drawing:
                identity = content_hash(Drawing, own.text, content, revision).hex()
                route = Route.CPU if native.queue is None else Route.GPU
                origin = Provenance(route=route, producer=native.files[0].name, revision=revision, specimen=subject, input=written, settings={"design": identity})
                return Drawing(name=identity, provenance=origin, files={**files, **{name: file for file, name in names.items()}, "design.json": own.text.encode()})

            return combined(moved, keyed((name, file_hash(file)) for file, name in names.items())).map(build)

        return combined(keyed((path, self.lookup.locate(path)) for path in places.values()), _library_files(design.library)).bind(assemble)


# --- [OPERATIONS] -----------------------------------------------------------------------


def open_materials(home: Path, source: Path | None, revision: str, materials: str, remember: Callable[[str], Outcome[object]], /) -> Outcome[MaterialLibrary]:
    """Resumes a study with its cached library, or records the digest of a new build."""
    build = "`nx run-many -t build -p rasm-materials rasm-meshes -c release` makes one, and --source takes its path"
    if revision:
        return Error(Fault.of(Reason.OUTSIDE, "--revision", f"a material, whose library is known by its content. {build}", member="the source of a press alone"))
    if materials and (home / materials).is_dir():
        return MaterialLibrary.open(path=home / materials / LIBRARY_STEM)

    def retain(held: tuple[str, Mapping[str, Path]], /) -> Outcome[MaterialLibrary]:
        (own, files), target = held, home / held[0]
        if materials not in {"", own}:
            return Error(Fault.of(Reason.ABSENT, home, f"This study was drawn by it. --source with {own} draws it anew", member=f"material library {materials}"))
        stored = Ok(target) if target.is_dir() else atomic_write(target, lambda stage: copy_files((file, stage / name) for name, file in files.items()), overwrite=False)
        found = stored.or_else_with(lambda faults: Ok(target) if target.is_dir() else Error(faults)).bind(lambda path: MaterialLibrary.open(path=path / LIBRARY_STEM))
        return found.bind(lambda library: remember(own).map(lambda _: library))

    if source is None or source.is_dir():
        library = MaterialLibrary.open().map_error(lambda faults: Fault.of(Reason.UNMET, "a material", f"{faults[0].message}. {build}", member="a built material library"))
    else:
        library = MaterialLibrary.open(path=library_base(source))
    return library.bind(_library_files).bind(retain)


def _design_stages(design: Design, /) -> tuple[Mapping[str, object], ...]:
    return tuple(chain.from_iterable(msgspec.convert(design.document.get(part, ()), tuple[dict[str, object], ...]) for part in DESIGN_STAGES))


@cache
def _library_files(library: MaterialLibrary, /) -> Outcome[tuple[str, Mapping[str, Path]]]:
    binary, *shaders = library.native.files
    base, meshes = library.native.base, "rasm-meshes"
    measuring = next((folder for folder in (base.parent, base.parent.with_name(meshes)) if (folder / f"{meshes}.json").is_file()), base.parent)
    files = {
        library_file(base.with_name(LIBRARY_STEM)).name: binary,
        f"{LIBRARY_STEM}.json": base.with_name(f"{base.name}.json"),
        **{file.name.replace(base.name, LIBRARY_STEM, 1): file for file in shaders},
        **{file.name: file for file in (library_file(measuring / meshes), measuring / f"{meshes}.json")},
    }
    return keyed((name, file_hash(file)) for name, file in files.items()).map(lambda held: (content_hash(MaterialLibrary, held).hex(), files))


def _design_stages(design: Design, /) -> tuple[Mapping[str, object], ...]:
    return tuple(chain.from_iterable(msgspec.convert(design.document.get(part, ()), tuple[dict[str, object], ...]) for part in DESIGN_STAGES))
