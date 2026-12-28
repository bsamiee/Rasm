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
    """A material the library read with its fields, pictures and choice of variant, `stated` as its author wrote it. The lookup finds the pictures it names."""

    design: Design
    stated: str
    lookup: Lookup

    @property
    def stages(self) -> tuple[Mapping[str, object], ...]:
        """Steps as the author named them, each finished material under its own name."""
        return tuple(chain.from_iterable(msgspec.convert(self.design.document.get(part, ()), tuple[dict[str, object], ...]) for part in STAGES))

    @property
    def synonyms(self) -> frozenset[str]:
        """Names that count as recognizing the finished materials used."""
        chains = self.design.library.listing.chains
        names = {str(stage["chain"]) for stage in self.stages if "chain" in stage}
        return frozenset(word for name in names for word in (name.replace("_", " "), *msgspec.convert(stated(chains.get(name), "synonyms") or (), tuple[str, ...])))

    def described(self, _medium: Medium, /) -> str:
        """States the stages and finished materials in order."""
        stages = " + ".join("/".join(str(stage[key]) for key in ("stage", "base", "chain") if key in stage) for stage in self.stages)
        return f"design of {stages}"

    def shown(self, subject: str, /) -> Outcome[Mapping[str, Drawing]]:
        """Names a drawing by all a worker forms it from: the text of the design, its pictures and the library."""
        design, native = self.design, self.design.library.native
        places = {image.place: image.path for image in design.images if image.path}

        def named(pictures: Mapping[str, Path], library: tuple[str, Mapping[str, Path]], /) -> Outcome[Mapping[str, Drawing]]:
            names = {file: f"pictures/{number}{file.suffix}" for number, file in enumerate(dict.fromkeys(pictures.values()))}
            moved = design.edited({place: {"path": names[pictures[path]]} for place, path in places.items()}) if places else Ok(design)
            revision, files = library

            def drawn(own: Design, content: Mapping[str, bytes], /) -> Mapping[str, Drawing]:
                identity = content_hash(Drawing, own.text, content, revision).hex()
                route = Route.CPU if native.queue is None else Route.GPU
                origin = Provenance(route=route, producer=native.files[0].name, revision=revision, specimen=subject, input=self.stated, settings={"design": identity})
                sent = {**files, **{name: file for file, name in names.items()}, "design.json": own.text.encode()}
                return {"": Drawing(name=identity, provenance=origin, files=sent)}

            return combined(moved, keyed((name, file_hash(file)) for file, name in names.items())).map(drawn)

        return combined(keyed((path, self.lookup.found(path)) for path in places.values()), packed(design.library)).bind(named)
