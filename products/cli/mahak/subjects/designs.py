"""What a row states about a subject and what a material design gives a drawing machine."""

from collections.abc import Mapping
from itertools import chain
from pathlib import Path
from typing import Final

from expression import Ok
import msgspec

from rasm.mahak.rendering.drawings import Drawing, packed
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Capture
from rasm.mahak.subjects.sources import Lookup, Provenance, Route, Stated
from rasm.records.faults import combined, keyed, Outcome
from rasm.records.hashes import content_hash, file_hash
from rasm.textures.materials.designs import Design
from rasm.textures.materials.listing import stated

# --- [VALUES] ---------------------------------------------------------------------------

STAGES: Final = ("formed", "weathered")
"""Lists of a design that hold its steps."""

# --- [TYPES] ----------------------------------------------------------------------------


class Entry(Stated, frozen=True, kw_only=True):
    """What a row states beside a design, or about the candidate or pictures it names."""

    candidate: str = ""
    provenance: Provenance = Provenance()
    captures: tuple[Capture, ...] = ()
    source: str = ""


class Material(msgspec.Struct, frozen=True):
    """A material in one piece for each variant its row states, "" naming the only one: what the author wrote of it, and what the library read. The lookup finds the pictures it names."""

    pieces: Mapping[str, tuple[str, Design]]
    lookup: Lookup

    @property
    def synonyms(self) -> frozenset[str]:
        """Names that count as recognizing the finished materials used."""
        chains = {str(stage["chain"]): design.library.listing.chains for _, design in self.pieces.values() for stage in steps(design) if "chain" in stage}
        return frozenset(word for name, held in chains.items() for word in (name.replace("_", " "), *msgspec.convert(stated(held.get(name), "synonyms") or (), tuple[str, ...])))

    def described(self, _medium: Medium, /) -> str:
        """States the stages and finished materials in order, and the number of variants."""
        told = dict.fromkeys(" + ".join("/".join(str(stage[key]) for key in ("stage", "base", "chain") if key in stage) for stage in steps(design)) for _, design in self.pieces.values())
        return f"design of {' or '.join(told)}{f' in {len(self.pieces)} variants' if len(self.pieces) > 1 else ''}"

    def shown(self, subject: str, /) -> Outcome[Mapping[str, Drawing]]:
        """Forms each piece."""
        return keyed((name, self.formed(subject, *piece)) for name, piece in self.pieces.items())

    def formed(self, subject: str, written: str, design: Design, /) -> Outcome[Drawing]:
        """Names a drawing by all a worker forms it from: the text of the design, its pictures and the library."""
        native, places = design.library.native, {image.place: image.path for image in design.images if image.path}

        def named(pictures: Mapping[str, Path], library: tuple[str, Mapping[str, Path]], /) -> Outcome[Drawing]:
            names = {file: f"pictures/{number}{file.suffix}" for number, file in enumerate(dict.fromkeys(pictures.values()))}
            moved = design.edited({place: {"path": names[pictures[path]]} for place, path in places.items()}) if places else Ok(design)
            revision, files = library

            def drawn(own: Design, content: Mapping[str, bytes], /) -> Drawing:
                identity = content_hash(Drawing, own.text, content, revision).hex()
                route = Route.CPU if native.queue is None else Route.GPU
                origin = Provenance(route=route, producer=native.files[0].name, revision=revision, specimen=subject, input=written, settings={"design": identity})
                return Drawing(name=identity, provenance=origin, files={**files, **{name: file for file, name in names.items()}, "design.json": own.text.encode()})

            return combined(moved, keyed((name, file_hash(file)) for file, name in names.items())).map(drawn)

        return combined(keyed((path, self.lookup.found(path)) for path in places.values()), packed(design.library)).bind(named)


# --- [OPERATIONS] -----------------------------------------------------------------------


def steps(design: Design, /) -> tuple[Mapping[str, object], ...]:
    """Steps as the author named them, each finished material under its own name."""
    return tuple(chain.from_iterable(msgspec.convert(design.document.get(part, ()), tuple[dict[str, object], ...]) for part in STAGES))
