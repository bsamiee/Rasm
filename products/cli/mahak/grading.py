"""Values, scale, views, lights, classes and the judge's brief, each read from the tables of `grading.md` beside this module."""

from collections.abc import Iterable, Mapping
from functools import cache
from importlib import resources
import math
import re
import statistics
from typing import Final

from markdown_it import MarkdownIt
from markdown_it.tree import SyntaxTreeNode
import msgspec

# --- [VALUES] ---------------------------------------------------------------------------

DOCUMENT: Final = resources.files(__name__.rpartition(".")[0]).joinpath("grading.md")
_METERS: Final = {"m": 1.0, "cm": 1e-2, "mm": 1e-3}

# --- [TYPES] ----------------------------------------------------------------------------


class Value(msgspec.Struct, frozen=True):
    """One of the ten values a thing is graded for."""

    key: str
    value: str
    question_it_answers: str


class Light(msgspec.Struct, frozen=True):
    """One light a view is drawn in."""

    light: str
    setup: str


class View(msgspec.Struct, frozen=True):
    """One view of a thing, with what it spans, where the camera stands, its lights and the values it grades first."""

    view: str
    across: str
    camera: str
    light: str
    grades_first: str

    @property
    def name(self) -> str:
        """Name of the view as kits and judges write it."""
        return self.view.strip("`")

    @property
    def width(self) -> float:
        """Meters the view spans, the first length it states."""
        amount, unit = re.search(r"([\d.]+) (mm|cm|m)\b", self.across).groups()  # ty: ignore[possibly-missing-attribute]
        return float(amount) * _METERS[unit]

    @property
    def elevation(self) -> float:
        """Degrees of the camera above the plane, 90 for a view from the front."""
        return next((float(found[1]) for found in (re.search(r"(\d+)° above", self.camera),) if found), 90.0)

    @property
    def lights(self) -> tuple[Light, ...]:
        """Lights the view is drawn in, none for a view of the maps."""
        return tuple(light for light in grading().lights if light.light.casefold() in self.light.casefold())

    @property
    def still(self) -> bool:
        """Whether the view is one picture of a flat panel, where films run for seconds, `kin` takes seeds and `body` a solid."""
        return not re.search(r"\d s\b|seeds|sphere", f"{self.camera} {self.across}")


class Grading(msgspec.Struct, frozen=True):
    """Everything `grading.md` states that a program reads."""

    text: str
    values: tuple[Value, ...]
    views: tuple[View, ...]
    lights: tuple[Light, ...]
    grades: tuple[float, ...]
    classes: Mapping[str, Mapping[str, str]]
    brief: str

    def view(self, name: str, /) -> View:
        """Returns a view by name, or raises `LookupError` naming those the file holds."""
        held = {view.name: view for view in self.views}
        if name not in held:
            raise LookupError(f"grading.md holds no view {name}, but {', '.join(held)}")
        return held[name]

    def overall(self, grades: Iterable[float], /) -> float:
        """Returns the overall grade of ten values: their mean, at most the lowest and 1, cut to one decimal."""
        held = tuple(grades)
        return math.floor(10.0 * min(statistics.fmean(held), min(held) + 1.0) + 1e-9) / 10.0

    def scaled(self, grade: float, /) -> float:
        """Returns the grade the scale allows at or below one a judge wrote: half steps below 9, then 9, 9.3, 9.5 and 10."""
        steps = sorted({*self.grades, *(step / 2.0 for step in range(2, 18))})
        return max((step for step in steps if step <= grade + 1e-9), default=steps[0])


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def grading() -> Grading:
    """Reads `grading.md` once: each table by the label of its head, the brief as the block that addresses a judge."""
    text = DOCUMENT.read_text()
    tree = SyntaxTreeNode(MarkdownIt().enable("table").parse(text))
    tables = tuple(tuple(tuple(cell.children[0].content for cell in row.children) for part in table.children for row in part.children) for table in tree.walk() if table.type == "table")

    def rows(label: str, /) -> Iterable[Mapping[str, str]]:
        return (dict(zip((name.strip("[]").lower() for name in head), row, strict=True)) for head, *body in tables if label in head for row in body)

    meanings = tuple(rows("[EFFECT]")) + tuple(rows("[INTERFACE]"))
    return Grading(
        text=text,
        values=msgspec.convert(tuple(rows("[QUESTION_IT_ANSWERS]")), tuple[Value, ...]),
        views=msgspec.convert(tuple(rows("[VIEW]")), tuple[View, ...]),
        lights=msgspec.convert(tuple(rows("[SETUP]")), tuple[Light, ...]),
        grades=tuple(float(row["grade"]) for row in rows("[READS_AS]")),
        classes={kind: {row["value"]: meaning for row in meanings for name, meaning in row.items() if name == kind} for row in meanings for kind in row.keys() - {"index", "value"}},
        brief=next(node.content for node in tree.walk() if node.type == "fence" and "<subject>" in node.content),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DOCUMENT", "Grading", "Light", "Value", "View", "grading"]
