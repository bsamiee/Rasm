"""Procedural material designs packaged for drawing workers."""

from collections.abc import Mapping
from itertools import chain
from pathlib import Path
from typing import Final

from expression import Ok
import msgspec

from rasm.mahak.rendering.drawings import Drawing, pack_library
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Lookup, Provenance, Route
from rasm.records.faults import combined, keyed, Outcome
from rasm.records.hashes import content_hash, file_hash
from rasm.textures.materials.designs import Design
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
        """Builds one worker drawing per variant."""
        return keyed((name, self._build_drawing(subject, *piece)) for name, piece in self.pieces.items())

    def _build_drawing(self, subject: str, written: str, design: Design, /) -> Outcome[Drawing]:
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

        return combined(keyed((path, self.lookup.locate(path)) for path in places.values()), pack_library(design.library)).bind(assemble)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _design_stages(design: Design, /) -> tuple[Mapping[str, object], ...]:
    return tuple(chain.from_iterable(msgspec.convert(design.document.get(part, ()), tuple[dict[str, object], ...]) for part in DESIGN_STAGES))
