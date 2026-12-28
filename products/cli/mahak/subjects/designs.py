"""Designs that form a thing, in the document the material library reads."""

from collections.abc import Mapping
from pathlib import Path
import re

import msgspec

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

    @classmethod
    def chain(cls, word: str, /) -> "Document | None":
        """Reads presets written one after another, `stage/preset+stage/preset`."""
        presets = tuple(re.fullmatch(r"(\w+)(?:/([\w-]+))?", part.strip()) for part in word.split("+"))
        formed = tuple({"stage": preset[1], **({"base": preset[2]} if preset[2] else {})} for preset in presets if preset is not None)
        return cls(formed=formed) if len(formed) == len(presets) else None


class Design(msgspec.Struct, frozen=True, kw_only=True):
    """A design with the folder its pictures are named from, which stays out of the document."""

    document: Document
    folder: Path = Path()
