"""Designs that form a thing, in the document the material library reads, with the pictures they name."""

from collections.abc import Iterator, Mapping
from itertools import chain
from pathlib import Path
import re

from expression import Error, Ok
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Document(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A design as the material library states one: stages that form the thing, stages that wear it, the fields they share and where its numbers come from."""

    formed: tuple[Mapping[str, object], ...] = ()
    weathered: tuple[Mapping[str, object], ...] = ()
    fields: Mapping[str, Mapping[str, object]] = {}
    source: str = ""

    @property
    def stages(self) -> tuple[Mapping[str, object], ...]:
        """Every stage in the order it forms the thing."""
        return self.formed + self.weathered

    @property
    def pictures(self) -> tuple[str, ...]:
        """Names of the pictures it reads: one a press prints, or one that drives a control."""

        def named(node: object, /) -> Iterator[str]:
            match node:
                case {"stage": "picture", "file": str(name)} | {"kind": "image", "image": str(name)}:
                    yield name
                case Mapping():
                    yield from chain.from_iterable(map(named, node.values()))
                case list() | tuple():
                    yield from chain.from_iterable(map(named, node))
                case _:
                    return

        return tuple(dict.fromkeys(named((*self.stages, self.fields))))

    @classmethod
    def chain(cls, word: str, /) -> "Document | None":
        """Reads presets written one after another, `stage/preset+stage/preset`."""
        presets = tuple(re.fullmatch(r"(\w+)(?:/([\w-]+))?", part.strip()) for part in word.split("+"))
        formed = tuple({"stage": preset[1], **({"base": preset[2]} if preset[2] else {})} for preset in presets if preset is not None)
        return cls(formed=formed) if len(formed) == len(presets) else None


class Design(msgspec.Struct, frozen=True, kw_only=True):
    """A design with the file behind every picture its document names, which keeps the folders of one machine out of the document."""

    document: Document
    files: Mapping[str, Path] = {}

    @classmethod
    def of(cls, document: Document, folders: tuple[Path, ...], /) -> "Outcome[Design]":
        """Finds each named picture in the first folder that holds it."""

        def found(name: str, /) -> Outcome[tuple[str, Path]]:
            file = next((file for folder in folders if (file := folder / name).is_file()), None)
            return Ok((name, file.resolve())) if file is not None else Error(Fault.of(Reason.ABSENT, folders, member=name))

        return accumulated(map(found, document.pictures)).map(lambda files: cls(document=document, files=dict(files)))
