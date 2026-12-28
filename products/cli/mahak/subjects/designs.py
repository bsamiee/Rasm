"""Designs that form a thing, in the documents the material and print libraries read."""

from collections.abc import Mapping
from pathlib import Path
import re

from expression import Error, Ok
import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.maps import titled
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Document(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A design as the material library states one: stages that form the thing, stages that wear it, the fields and chains they share, its variants and where its numbers come from."""

    formed: tuple[Mapping[str, object], ...] = ()
    weathered: tuple[Mapping[str, object], ...] = ()
    fields: Mapping[str, Mapping[str, object]] = {}
    chains: Mapping[str, object] = {}
    variants: Mapping[str, object] = {}
    source: str = ""

    @property
    def stages(self) -> tuple[Mapping[str, object], ...]:
        """Every stage in the order it forms the thing."""
        return self.formed + self.weathered

    @property
    def printed(self) -> bool:
        """Whether a press forms it, from plates, ink and paper."""
        return any(stage.get("stage") == "print_process" for stage in self.stages)

    @classmethod
    def chain(cls, word: str, /) -> "Document | None":
        """Reads materials written one after another, `satin_copper+material_scratches/ticks`: a finished one by its name, or a stage with a preset. Every stage opens with `material_`, and no finished material does."""
        parts = tuple(re.fullmatch(r"(\w+)(?:/([\w-]+))?", part.strip()) for part in word.split("+"))
        formed = tuple({"stage": part[1], "base": part[2]} if part[2] else {"stage" if part[1].startswith("material_") else "chain": part[1]} for part in parts if part is not None)
        return cls(formed=formed) if len(formed) == len(parts) else None


class Design(msgspec.Struct, frozen=True, kw_only=True):
    """A design with the folders its pictures are named from, its own and those of a reference library, which stay out of the document."""

    document: Document
    folder: Path = Path()
    library: tuple[Path, ...] = ()

    @property
    def medium(self) -> Medium:
        """What it is graded as where nobody states it."""
        return Medium.PRINT if self.document.printed else Medium.MATERIAL

    @property
    def description(self) -> str:
        """The stages and finished materials it lays over each other."""
        return f"design of {' + '.join('/'.join(str(stage[key]) for key in ('stage', 'base', 'chain') if key in stage) for stage in self.document.stages)}"

    def picture(self, name: str, /) -> Outcome[Path]:
        """Finds a picture by its path from the folder of the design, or by the title of its folder in the library, `title/picture.tif`."""
        path = Path(name)
        own = self.folder / path.expanduser()
        match own.is_file(), path.parent.parts:
            case True, _:
                return Ok(own)
            case False, ():
                return Error(Fault.of(Reason.ABSENT, self.folder, member=name))
            case _:
                return titled(self.library, str(path.parent)).map(lambda folder: folder / path.name)
