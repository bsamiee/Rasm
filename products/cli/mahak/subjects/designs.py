"""What a row states about a subject and what a material design gives a drawing machine."""

from collections.abc import Mapping
from itertools import chain
from pathlib import Path

from expression import Ok
import msgspec

from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Capture
from rasm.mahak.subjects.sources import Lookup, Provenance, Route, Stated
from rasm.records.faults import combined, keyed, Outcome
from rasm.records.hashes import ContentHash
from rasm.textures.materials.designs import Design
from rasm.textures.materials.listing import stated

# --- [TYPES] ----------------------------------------------------------------------------


class Entry(Stated, frozen=True, kw_only=True):
    """What a row states beside a design, or about the candidate or pictures it names."""

    candidate: str = ""
    provenance: Provenance = Provenance()
    captures: tuple[Capture, ...] = ()
    source: str = ""


class Material(msgspec.Struct, frozen=True):
    """A material the library read with its fields, pictures and choice of variant."""

    design: Design
    lookup: Lookup

    @property
    def stages(self) -> tuple[Mapping[str, object], ...]:
        """Steps as the author named them, each finished material under its own name."""
        return tuple(chain.from_iterable(msgspec.convert(self.design.document.get(part, ()), tuple[dict[str, object], ...]) for part in ("formed", "weathered")))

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
        """Names a drawing by the design, the library and every picture, rebasing the paths for the worker."""
        design, native = self.design, self.design.library.native
        names = dict.fromkeys(image.path for image in design.images if image.path)

        def packed(pictures: Mapping[str, Path], /) -> Outcome[Mapping[str, Drawing]]:
            paths = {path: f"pictures/{number}{path.suffix}" for number, path in enumerate(dict.fromkeys(pictures.values()))}
            edits = {image.place: {"path": paths[pictures[image.path]]} for image in design.images if image.path}

            def drawn(identity: ContentHash, revision: ContentHash, sent: Design, /) -> Mapping[str, Drawing]:
                files = {file.name: file for file in native.files[0].parent.iterdir()}
                origin = Provenance(
                    route=Route.CPU if native.queue is None else Route.GPU,
                    producer=native.files[0].name,
                    revision=revision.hex(),
                    specimen=subject,
                    input=design.text,
                    settings={"design": identity.hex()},
                )
                return {"": Drawing(name=identity.hex(), provenance=origin, files={**files, "design.json": sent.text.encode(), **{name: path for path, name in paths.items()}})}

            return combined(design.identity(files=pictures), native.identity, design.edited(edits) if edits else Ok(design)).map(drawn)

        return keyed((name, self.lookup.found(name)) for name in names).bind(packed)
