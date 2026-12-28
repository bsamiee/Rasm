"""What a judge answers: a substance named, a preference, ratings with located defects, a diagnosis beside the reference, and everything one judge returned."""

from collections.abc import Mapping
from functools import cached_property
from typing import Annotated

import msgspec

from rasm.mahak.comparisons.pairs import Position
from rasm.mahak.rubric.attributes import Attribute, Discrimination, scaled, Severity
from rasm.mahak.views.frames import Frame

# --- [TYPES] ----------------------------------------------------------------------------

# --- [BLIND]


class Recognition(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """The substance of one picture, named without knowing the subject, and the place to look at closer."""

    observation: str
    substance: str
    x: int
    y: int


class Preference(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """What shows on each side of one pair, the side wanted and the side that shows a real thing, None where neither stands out."""

    left: str
    right: str
    wanted: Position | None
    real: Position | None
    told: Discrimination


class Defect(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A visible loss at a position in a picture, its center and width in pixels from the top left."""

    picture: str
    x: int
    y: int
    across: int
    severity: Severity
    loss: str

    def located(self, frame: Frame, /) -> bool:
        """Whether it names a loss inside a picture of this size."""
        return 0 <= self.x < frame.columns and 0 <= self.y < frame.rows and 0 < self.across <= max(frame.columns, frame.rows) and bool(self.loss.strip())


class Rating(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """One attribute of one anonymous side: the picture that decides it, what shows there, its defects and the grade, None where the pictures do not show it."""

    position: Position
    attribute: Attribute
    picture: str
    observation: str
    defects: tuple[Defect, ...]
    grade: Annotated[float, msgspec.Meta(ge=1.0, le=10.0)] | None

    @property
    def score(self) -> float | None:
        """The step of the scale its grade and its defects leave, None for an abstention."""
        return None if self.grade is None else scaled(self.grade, (defect.severity for defect in self.defects))


class Assessment(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """The ratings of both sides in one condition."""

    ratings: tuple[Rating, ...]


# --- [REVEALED]


class Difference(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A defect of the candidate beside the reference, its likely cause, another one, and the observation that would tell them apart."""

    attribute: Attribute
    defect: Defect
    candidate: str
    reference: str
    cause: str
    alternative: str
    test: str


class Diagnosis(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """The differences a judge confirms with the sides named, and the strengths to keep."""

    differences: tuple[Difference, ...] = ()
    strengths: tuple[str, ...] = ()


# --- [RECORDS]


class Usage(msgspec.Struct, frozen=True, omit_defaults=True):
    """What questions cost: how many were asked, the pictures they showed and the tokens read and written."""

    questions: int = 0
    pictures: int = 0
    read: int = 0
    written: int = 0

    def __add__(self, other: "Usage", /) -> "Usage":
        """Adds the cost of other questions."""
        return Usage(self.questions + other.questions, self.pictures + other.pictures, self.read + other.read, self.written + other.written)


class Judgment(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Everything one judge returned, each picture named by its file in the comparison and each defect placed in the pixels of that file.

    `ratings` are those of the candidate and `reference` those of the thing beside it. `repeated` pairs the ratings of
    one question with those of the same question asked again. `fallen` lists the judge's own blind marks that it did not
    find again beside the reference. `waiting` names questions without an answer yet, and `replaced` says why the judge
    does not count.
    """

    judge: str
    model: str
    recognitions: Mapping[str, Recognition] = {}
    preferences: Mapping[str, Preference] = {}
    ratings: tuple[Rating, ...] = ()
    reference: tuple[Rating, ...] = ()
    repeated: tuple[tuple[Rating, Rating], ...] = ()
    diagnosis: Diagnosis = Diagnosis()
    fallen: tuple[str, ...] = ()
    usage: Usage = Usage()
    waiting: tuple[str, ...] = ()
    replaced: str = ""
    open: tuple[str, ...] = ()

    @cached_property
    def grades(self) -> Mapping[Attribute, float]:
        """The weakest blind score of each attribute of the candidate."""
        return weakest(self.ratings)

    @cached_property
    def opponent(self) -> Mapping[Attribute, float]:
        """The weakest blind score of each attribute of the reference."""
        return weakest(self.reference)


# --- [OPERATIONS] -----------------------------------------------------------------------


def weakest(ratings: tuple[Rating, ...], /) -> Mapping[Attribute, float]:
    """Keeps the lowest score of each attribute, as a thing is believed no longer than its worst view."""
    return {attribute: min(given) for attribute in Attribute if (given := tuple(score for rating in ratings if rating.attribute is attribute and (score := rating.score) is not None))}
