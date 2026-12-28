"""The ten attributes a thing is graded for, and the scale of a grade with what a defect or a told pair leaves of it."""

from collections.abc import Iterable, Mapping
from enum import StrEnum
import math
import statistics
from typing import Final, Self

# --- [VALUES] ---------------------------------------------------------------------------

PASS: Final = 9.5
FLOOR: Final = 9.3
HALVES: Final = 9.0
UNNAMED: Final = 3.0
TRIALS: Final = 8

SCALE: Final[Mapping[float, str]] = {
    10.0: "Best photograph, or better",
    9.5: "Real. The defect needs a search",
    9.3: "Real. The defect needs a hint",
    9.0: "Real until a second look",
    8.0: "Good render, picked out after a look",
    7.0: "Render, right in most views",
    6.0: "Render, picked out at once",
    5.0: "Plain render of the right thing",
    4.0: "Rough version of the thing. One main trait of the subject is wrong",
    3.0: "Reads as another substance, or as a drawing",
    2.0: "Placeholder with one trace of the attribute",
    1.0: "Attribute is absent, or its map is constant where the real one varies",
}
STEPS: Final = tuple(sorted(SCALE.keys() | {half / 2.0 for half in range(2, int(2.0 * HALVES))}))

# --- [TYPES] ----------------------------------------------------------------------------


class Attribute(StrEnum):
    """One of the ten things a grade is given for, by its key, with the question it answers."""

    COLOR = "C", "Hues, values and their neighbors are those of the real thing"
    RELIEF = "R", "Shape is right in height and form, from the unit down to the grain"
    SHINE = "S", "Light leaves the skin as it does from the real thing"
    LIGHT_WITHIN = "L", "Light enters, scatters, tints and leaves, or is rightly stopped"
    FORMATION = "F", "Parts sit where a cause put them, and all channels tell one event"
    VARIETY = "V", "No two parts are alike, none is out of place, nothing repeats"
    DETAIL = "D", "New true structure appears at each closer view"
    MOTION = "M", "Look holds from far to near, and while light, camera or thing moves"
    HISTORY = "H", "Making, handling, weather and time left their traces"
    BEAUTY = "B", "People want it"

    question: str

    def __new__(cls, key: str, question: str) -> Self:
        """Builds an attribute named by its key that holds its question."""
        member = str.__new__(cls, key)
        member._value_, member.question = key, question
        return member

    @property
    def label(self) -> str:
        """Name of the attribute in words."""
        return self.name.replace("_", " ").capitalize()


class Severity(StrEnum):
    """Size of a defect from the moment a judge finds it, with the highest grade one, two or three of them leave an attribute.

    A defect counts once in each view it shows in.
    """

    LARGE = "large", "From the whole picture, before any crop is open", (7.0, 6.0, 5.0)
    MEDIUM = "medium", "In a crop at 1:1, without enlarging", (9.0, 8.0)
    SMALL = "small", "After enlarging, or after comparing with the photograph", (9.5, 9.3, 9.0)

    found: str
    leaves: tuple[float, ...]

    def __new__(cls, name: str, found: str, leaves: tuple[float, ...]) -> Self:
        """Builds a severity that holds when it is found and what it leaves."""
        member = str.__new__(cls, name)
        member._value_, member.found, member.leaves = name, found, leaves
        return member


class Discrimination(StrEnum):
    """When a judge told which side of a pair is real, with the highest grade of a thing told that way in most pairs."""

    AT_ONCE = "at once", 6.0
    AFTER_A_LOOK = "after a look", 8.0
    NOT_AT_ALL = "not at all", 10.0

    leaves: float

    def __new__(cls, name: str, leaves: float) -> Self:
        """Builds a moment that holds what it leaves."""
        member = str.__new__(cls, name)
        member._value_, member.leaves = name, leaves
        return member


# --- [OPERATIONS] -----------------------------------------------------------------------


def overall(grades: Iterable[float], /) -> float:
    """Returns the overall grade of the ten attributes: their mean, at most the lowest and 1, cut to one decimal."""
    held = tuple(grades)
    return math.floor(10.0 * min(statistics.fmean(held), min(held) + 1.0) + 1e-9) / 10.0


def scaled(grade: float, defects: Iterable[Severity], /) -> float:
    """Returns the step of the scale at or below a grade a judge wrote and what the defects found leave."""
    found = tuple(defects)
    least = min((grade, *(severity.leaves[min(found.count(severity), len(severity.leaves)) - 1] for severity in set(found))))
    return max((step for step in STEPS if step <= least + 1e-9), default=STEPS[0])


def tables() -> str:
    """Describes the scoring scale without disclosing a target grade or assuming camera conditions."""

    def table(head: tuple[str, ...], rows: Iterable[tuple[object, ...]], /) -> str:
        return "\n".join(f"| {' | '.join(map(str, row))} |" for row in (head, (":-",) * len(head), *rows))

    return "\n\n".join((
        table(("Key", "Attribute", "Question it answers"), ((attribute.value, attribute.label, attribute.question) for attribute in Attribute)),
        table(("Defect", "Found", "Highest grade with one, two, three or more"), ((severity.value, severity.found, ", ".join(f"{grade:g}" for grade in severity.leaves)) for severity in Severity)),
        table(("Grade", "Reads as"), ((f"{grade:g}", reading) for grade, reading in SCALE.items())),
        f"Half steps are allowed below {HALVES:g}.",
    ))
