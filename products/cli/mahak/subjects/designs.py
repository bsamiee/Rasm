"""Materials and prints a design forms: its document with the states it is stated in, and the pictures it names."""

from collections.abc import Callable, Mapping, Sequence
import copy
from functools import reduce
import re
from typing import Self

from expression import Error, Ok
import msgspec

from rasm.bindings.listing import named
from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Lookup
from rasm.records.faults import combined, Fault, keyed, Outcome, Reason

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
        return any(stage.get("stage") == "print" for stage in self.stages)

    def variant(self, name: str, /) -> Outcome[Self]:
        """Puts the edits of a variant in their places, and leaves the others out.

        Returns:
            The design it makes, or the fault of a name or a place the document lacks.
        """

        def edited(held: object, edit: tuple[str, object], /) -> object:
            place, value = edit
            return _placed(held, re.findall(r"[^.\[\]]+", place), value)

        def stated(variant: Variant, /) -> Outcome[Self]:
            try:
                return Ok(msgspec.convert(reduce(edited, variant.edits.items(), msgspec.to_builtins(copy.replace(self, variants={}))), type(self)))
            except (LookupError, ValueError) as error:
                return Error(Fault.of(Reason.INVALID, f"variant {name}", error))

        return named(self.variants, name, "the list of variants").bind(stated)

    @classmethod
    def chain(cls, word: str, /) -> "Document | None":
        """Reads materials written one after another, `satin_copper+material_scratches/ticks`: a finished one by its name, or a stage with a preset. Every stage opens with `material_`, and no finished material does."""
        parts = tuple(re.fullmatch(r"(?P<stage>material_\w+|\w+(?=/))(?:/(?P<base>[\w-]+))?|(?P<chain>\w+)", part.strip()) for part in word.split("+"))
        formed = tuple({key: text for key, text in part.groupdict().items() if text} for part in parts if part is not None)
        return cls(formed=formed) if len(formed) == len(parts) else None


class Design(msgspec.Struct, frozen=True, kw_only=True):
    """A design with the lookup that finds the pictures it names, which stays out of the document."""

    document: Document
    lookup: Lookup

    @property
    def medium(self) -> Medium:
        """What it is graded as where nobody states it."""
        return Medium.PRINT if self.document.printed else Medium.MATERIAL

    @property
    def pieces(self) -> Mapping[str, Outcome[Document]]:
        """The things it makes by the names of their specimens: a print a sheet for each of its variants, as prints differ from sheet to sheet, and any other design one."""
        return {name: self.document.variant(name) for name in self.document.variants if self.document.printed} or {"": Ok(self.document)}

    def described(self, _medium: Medium | None, /) -> str:
        """The stages and finished materials it lays over each other."""
        stages = " + ".join("/".join(str(stage[key]) for key in ("stage", "base", "chain") if key in stage) for stage in self.document.stages)
        return f"design of {stages}{f' on {len(self.pieces)} sheets' if len(self.pieces) > 1 else ''}"

    def shown(self, subject: str, form: "Outcome[Callable[[Design, str], Outcome[Drawing]]]", /) -> Outcome[Mapping[str, Drawing]]:
        """Forms each piece of it."""
        return combined(keyed(self.pieces.items()), form).bind(lambda pieces, form: keyed((name, form(copy.replace(self, document=piece), subject)) for name, piece in pieces.items()))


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
            names = {str(row["name"]): nth for nth, row in reversed(tuple(enumerate(rows))) if isinstance(row, Mapping) and "name" in row}
            nth = names[step] if step in names else int(step)
            return [*rows[:nth], _placed(rows[nth], rest, value), *rows[nth + 1 :]]
        case _:
            raise ValueError(f"{'.'.join(steps)} goes into a value that holds nothing")
