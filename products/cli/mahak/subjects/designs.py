"""Things as a file states them, and the materials and prints a design forms."""

from collections.abc import Callable, Mapping, Sequence
import copy
from functools import reduce
import re
from typing import Self

from expression import Error, Ok
import msgspec

from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Capture
from rasm.mahak.subjects.sources import Lookup, Provenance, Stated
from rasm.records.faults import combined, Fault, keyed, named, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Variant(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A named state of a design: new values by their places, `formed.0.file`, a stage by its number or its `name`."""

    edits: Mapping[str, object] = {}
    approved: bool = False


class Entry(Stated, frozen=True, kw_only=True):
    """One thing as a file states it, a row of a list or a whole manifest, paths starting at its folder.

    The thing is a `candidate` by its word, a design by its stages or, without either, the pictures its `captures` name,
    every one beside the file where it has none. `source` says where the numbers of a design come from.
    """

    candidate: str = ""
    provenance: Provenance = Provenance()
    captures: tuple[Capture, ...] = ()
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
        """Whether a press forms it."""
        return any(stage.get("stage") == "print" for stage in self.stages)

    def variant(self, name: str, /) -> Outcome[Self]:
        """Puts the edits of a variant in their places, and leaves the others out."""

        def stated(variant: Variant, /) -> Outcome[Self]:
            plain, edits = msgspec.to_builtins(copy.replace(self, variants={})), variant.edits.items()
            try:
                return Ok(msgspec.convert(reduce(lambda held, edit: _placed(held, re.findall(r"[^.\[\]]+", edit[0]), edit[1]), edits, plain), type(self)))
            except (LookupError, ValueError) as error:
                return Error(Fault.of(Reason.INVALID, f"variant {name}", error))

        return named("the list of variants", name, self.variants).bind(stated)

    @classmethod
    def chain(cls, word: str, /) -> "Entry | None":
        """Reads `patched_corrugated_roof+material_scratches/ticks`: finished materials by name, and stages, which alone open with `material_`, with a preset."""
        parts = tuple(re.fullmatch(r"(?P<stage>material_\w+|\w+(?=/))(?:/(?P<base>[\w-]+))?|(?P<chain>\w+)", part.strip()) for part in word.split("+"))
        formed = tuple({key: text for key, text in part.groupdict().items() if text} for part in parts if part is not None)
        return cls(formed=formed) if len(formed) == len(parts) else None


class Design(msgspec.Struct, frozen=True, kw_only=True):
    """A design with the lookup that finds the pictures it names."""

    document: Entry
    lookup: Lookup

    @property
    def pieces(self) -> Mapping[str, Outcome[Entry]]:
        """What it makes by the names of the specimens: of a print a sheet for each variant, as prints differ from sheet to sheet."""
        return {name: self.document.variant(name) for name in self.document.variants if self.document.printed} or {"": Ok(self.document)}

    def described(self, _medium: Medium, /) -> str:
        """The stages and finished materials it lays over each other."""
        stages = " + ".join("/".join(str(stage[key]) for key in ("stage", "base", "chain") if key in stage) for stage in self.document.stages)
        return f"design of {stages}{f' on {len(self.pieces)} sheets' if len(self.pieces) > 1 else ''}"

    def shown(self, subject: str, form: "Outcome[Callable[[Design, str], Outcome[Drawing]]]", /) -> Outcome[Mapping[str, Drawing]]:
        """Forms each piece."""
        return combined(keyed(self.pieces.items()), form).bind(lambda pieces, form: keyed((name, form(copy.replace(self, document=piece), subject)) for name, piece in pieces.items()))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _placed(held: object, steps: Sequence[str], value: object, /) -> object:
    match held, steps:
        case _, []:
            return value
        case {**members}, [step, *rest]:
            return {**members, step: _placed(members.get(step, {}), rest, value)}
        case [*rows], [step, *rest]:
            names = {name: nth for nth, row in reversed(tuple(enumerate(rows))) for name in _names(row)}
            nth = range(len(rows))[int(names.get(step, step))]
            return [*rows[:nth], _placed(rows[nth], rest, value), *rows[nth + 1 :]]
        case _:
            raise ValueError(f"{'.'.join(steps)} goes into a value that holds nothing")


def _names(entry: object, /) -> tuple[str, ...]:
    match entry:
        case {"name": name}:
            return (str(name),)
        case _:
            return ()
