"""Designs that form a thing, in the documents the material and print libraries read."""

from collections.abc import Mapping, Sequence
import copy
from functools import reduce
from pathlib import Path
import re

from expression import Error, Ok
import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.maps import titled
from rasm.records.faults import Fault, keyed, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Variant(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A named state of a design: new values by their places in its document, `formed.0.file`, a stage by its number or its `name`."""

    edits: Mapping[str, object] = {}
    approved: bool = False


class Document(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A design as the material library states one: stages that form the thing, stages that wear it, the fields and chains they share, its variants and where its numbers come from."""

    formed: tuple[Mapping[str, object], ...] = ()
    weathered: tuple[Mapping[str, object], ...] = ()
    fields: Mapping[str, Mapping[str, object]] = {}
    chains: Mapping[str, object] = {}
    variants: Mapping[str, Variant] = {}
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
        stages = " + ".join("/".join(str(stage[key]) for key in ("stage", "base", "chain") if key in stage) for stage in self.document.stages)
        return f"design of {stages}{f' on {len(self.document.variants)} sheets' if self.document.printed and self.document.variants else ''}"

    @property
    def pieces(self) -> "Outcome[Mapping[str, Design]]":
        """The things it makes, each by the name of its specimen: a print a sheet for each of its variants, as prints differ from sheet to sheet, and any other design one.

        Returns:
            The designs, or the fault of an edit whose place the document lacks.
        """
        if not (self.document.printed and self.document.variants):
            return Ok({"": self})
        plain = msgspec.to_builtins(copy.replace(self.document, variants={}))

        def edited(name: str, variant: Variant, /) -> Outcome[Design]:
            try:
                changed = reduce(lambda held, edit: _placed(held, re.findall(r"[^.\[\]]+", edit[0]), edit[1]), variant.edits.items(), plain)
                return Ok(copy.replace(self, document=msgspec.convert(changed, Document)))
            except (LookupError, ValueError) as error:
                return Error(Fault.of(Reason.INVALID, f"variant {name}", error))

        return keyed((name, edited(name, variant)) for name, variant in self.document.variants.items())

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


# --- [OPERATIONS] -----------------------------------------------------------------------


def _placed(held: object, steps: Sequence[str], value: object, /) -> object:
    """Puts a value at a place of nested mappings and lists, a list reached by a number or by the `name` of one of its rows.

    Returns:
        What was held with the value in its place.

    Raises:
        ValueError: A step is neither a name nor a number of a list, or goes into a plain value.
    """
    match held, steps:
        case _, []:
            return value
        case {**members}, [step, *rest]:
            return {**members, step: _placed(members.get(step, {}), rest, value)}
        case [*rows], [step, *rest]:
            at = next((nth for nth, row in enumerate(rows) if isinstance(row, Mapping) and row.get("name") == step), None)
            nth = int(step) if at is None else at
            return [*rows[:nth], _placed(rows[nth], rest, value), *rows[nth + 1 :]]
        case _:
            raise ValueError(f"{'.'.join(steps)} goes into a value that holds nothing")
