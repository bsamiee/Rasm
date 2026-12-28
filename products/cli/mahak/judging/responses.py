"""What a judge answers: a substance named, a preference, ratings with located defects, a diagnosis beside the reference, and everything one judge returned."""

from collections.abc import Mapping
from typing import Annotated

import msgspec

from rasm.mahak.comparisons.pairs import Position
from rasm.mahak.rubric.attributes import Attribute, Discrimination, scaled, Severity
from rasm.mahak.views.frames import Frame
from rasm.records.iterables import grouped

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
    candidate: str = ""
    reference: str = ""
    cause: str = ""
    alternative: str = ""
    test: str = ""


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


class Judgment(msgspec.Struct, frozen=True, kw_only=True):
    """Everything one judge returned, each picture named by its file in the comparison and each defect placed in the pixels of that file.

    `asked` is the model the judge was named with and `model` the one that says it answered, or every one of them.
    `ratings` are those of the candidate and `reference` those of the thing beside it. `moves` hold how far each
    rating moved when its question came again. `lacking` counts the blind questions without an answer, `refusals` say
    why where somebody was asked, and `folder` is where a judge who answers by hand finds what is open. `diagnosis` is
    None until the judge has looked at its marks beside the reference.
    """

    judge: str
    asked: str
    model: str
    recognitions: Mapping[str, Recognition] = {}
    preferences: Mapping[str, Preference] = {}
    ratings: tuple[Rating, ...] = ()
    reference: tuple[Rating, ...] = ()
    moves: tuple[float, ...] = ()
    diagnosis: Diagnosis | None = None
    usage: Usage = Usage()
    lacking: int = 0
    refusals: tuple[str, ...] = ()
    folder: str = ""

    @property
    def models(self) -> frozenset[str]:
        """The names its model goes by. Two judges who share one are not independent."""
        return frozenset(name.casefold() for name in (self.asked, self.model))

    @property
    def marks(self) -> tuple[Difference, ...]:
        """Every defect it marked on the candidate before the sides were named, the most severe on the weakest rating first and one at each place."""
        severities = tuple(Severity)
        ranked = sorted(((rating, defect) for rating in self.ratings for defect in rating.defects), key=lambda row: (severities.index(row[1].severity), row[0].score or 0.0))
        return tuple(group[0] for group in grouped(((defect.picture, defect.x, defect.y), Difference(rating.attribute, defect, candidate=defect.loss)) for rating, defect in ranked).values())


# --- [OPERATIONS] -----------------------------------------------------------------------


def weakest(ratings: tuple[Rating, ...], /) -> Mapping[Attribute, float]:
    """Keeps the lowest score of each attribute, as a thing is believed no longer than its worst view."""
    return {attribute: min(given) for attribute in Attribute if (given := tuple(score for rating in ratings if rating.attribute is attribute and (score := rating.score) is not None))}
