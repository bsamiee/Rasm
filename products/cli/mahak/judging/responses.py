"""What a judge answers: a substance named, a preference, ratings with located defects or a diagnosis beside the reference, and what has to hold for each to count."""

from collections import Counter
from collections.abc import Iterable, Iterator, Mapping
import copy
import math
from typing import Annotated, override, Self, TYPE_CHECKING

import msgspec

from rasm.mahak.comparisons.comparison import Comparison, Position
from rasm.mahak.rubric.attributes import Attribute, Discrimination, scaled, Severity
from rasm.mahak.views.frames import Frame, Side

if TYPE_CHECKING:
    from rasm.mahak.judging.sessions import Session

# --- [TYPES] ----------------------------------------------------------------------------

# --- [DEFECTS]


class Defect(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A visible loss at a position in a picture, its center and width in pixels from the top left."""

    picture: str
    x: int
    y: int
    across: int
    severity: Severity
    loss: str

    def within(self, pictures: Mapping[str, Frame], /) -> bool:
        """Whether it names a loss inside one of some pictures."""
        frame = pictures.get(self.picture)
        return frame is not None and 0 <= self.x < frame.columns and 0 <= self.y < frame.rows and 0 < self.across <= max(frame.columns, frame.rows) and bool(self.loss.strip())

    def moved(self, own: Frame, other: Frame, name: str, /) -> "Defect":
        """The same loss in the pixels of another cut of its source, under the name of that picture."""
        x, y = spot(own, other, self.x, self.y)
        across = round(self.across * own.native[2] / own.columns * other.columns / other.native[2])
        return copy.replace(self, picture=name, x=x, y=y, across=min(max(1, across), max(other.columns, other.rows)))

    def touches(self, other: "Defect", pictures: Mapping[str, Frame], /) -> bool:
        """Whether two defects of some pictures meet in the source both were cut out of."""
        own, beside = pictures[self.picture], pictures[other.picture]
        apart = math.dist(own.source_pixel(self.x, self.y), beside.source_pixel(other.x, other.y))
        reach = self.across * own.native[2] / own.columns + other.across * beside.native[2] / beside.columns
        return (own.source, own.index) == (beside.source, beside.index) and apart <= reach / 2.0


class Difference(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A defect of the candidate beside the reference, its likely cause, another one, and the observation that would tell them apart."""

    attribute: Attribute
    defect: Defect
    candidate: str
    reference: str
    cause: str
    alternative: str
    test: str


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


# --- [ANSWERS]

type Answer = Recognition | Preference | Assessment | Diagnosis


class Recognition(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """The substance of one picture, named without knowing the subject, and the place to look at closer."""

    observation: str
    substance: str
    x: int
    y: int

    def claims(self, session: "Session", /) -> Iterable[tuple[str, bool]]:
        """What it takes to answer its question, each named by its field with whether it holds."""
        (frame,) = session.pictures.values()
        return ("$.substance names nothing", bool(self.substance.strip())), ("$.x and $.y lie outside the picture", 0 <= self.x < frame.columns and 0 <= self.y < frame.rows)

    def placed(self, session: "Session", comparison: Comparison, /) -> Self:
        """Puts all it points at in the pictures of the comparison, which those of its question were cut out of."""
        (frame,) = session.pictures.values()
        x, y = spot(frame, comparison.pictures[frame.file], self.x, self.y)
        return msgspec.structs.replace(self, x=x, y=y)


class Preference(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """What shows on each side of one pair, the side wanted and the side that shows a real thing, None where neither stands out."""

    left: str
    right: str
    wanted: Position | None
    real: Position | None
    told: Discrimination

    def claims(self, _session: "Session", /) -> Iterable[tuple[str, bool]]:
        """What it takes to answer its question, each named by its field with whether it holds."""
        return (("$.told contradicts $.real", (self.real is None) == (self.told is Discrimination.NOT_AT_ALL)),)

    def placed(self, _session: "Session", _comparison: Comparison, /) -> Self:
        """Leaves it as it is, as it points at nothing."""
        return self


class Assessment(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """The ratings of both sides in one condition."""

    ratings: tuple[Rating, ...]

    def claims(self, session: "Session", /) -> Iterator[tuple[str, bool]]:
        """What it takes to answer its question, each named by its field with whether it holds."""
        given = Counter((rating.position, rating.attribute) for rating in self.ratings)
        for key in dict.fromkeys((*session.asked, *given)):
            yield f"$.ratings holds {given[key]} ratings for {key[1].label} on the {key[0]}", given[key] == int(key in session.asked)
        for at, rating in enumerate(self.ratings):
            own = session.shown(session.sides[rating.position])
            yield f"$.ratings[{at}].picture is no picture of the {rating.position}", rating.picture in own
            yield from ((f"$.ratings[{at}].defects[{nth}] names no loss inside a picture of the {rating.position}", defect.within(own)) for nth, defect in enumerate(rating.defects))

    def placed(self, session: "Session", comparison: Comparison, /) -> Self:
        """Puts all it points at in the pictures of the comparison, which those of its question were cut out of."""
        ratings = (copy.replace(rating, picture=session.pictures[rating.picture].file, defects=tuple(session.traced(defect, comparison) for defect in rating.defects)) for rating in self.ratings)
        return msgspec.structs.replace(self, ratings=tuple(ratings))


class Diagnosis(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """The differences a judge confirms with the sides named, and the strengths to keep."""

    differences: tuple[Difference, ...]
    strengths: tuple[str, ...]

    def claims(self, session: "Session", /) -> Iterator[tuple[str, bool]]:
        """What it takes to answer its question, each named by its field with whether it holds."""
        own = session.shown(Side.CANDIDATE)
        return ((f"$.differences[{at}].defect names no loss inside a picture of the {Side.CANDIDATE}", held.defect.within(own)) for at, held in enumerate(self.differences))

    def placed(self, session: "Session", comparison: Comparison, /) -> Self:
        """Puts all it points at in the pictures of the comparison, which those of its question were cut out of."""
        return msgspec.structs.replace(self, differences=tuple(copy.replace(held, defect=session.traced(held.defect, comparison)) for held in self.differences))


# --- [COSTS]


class Usage(msgspec.Struct, frozen=True, omit_defaults=True):
    """What questions cost: how many were asked, the pictures they showed and the tokens read and written."""

    questions: int = 0
    pictures: int = 0
    read: int = 0
    written: int = 0

    def __add__(self, other: "Usage", /) -> "Usage":
        """Adds the cost of other questions."""
        return Usage(self.questions + other.questions, self.pictures + other.pictures, self.read + other.read, self.written + other.written)

    @override
    def __str__(self) -> str:
        """How much is left to ask."""
        return f"{self.questions} questions with {self.pictures} pictures" if self.questions else "nothing left to ask"


# --- [OPERATIONS] -----------------------------------------------------------------------


def spot(own: Frame, other: Frame, x: int, y: int, /) -> tuple[int, int]:
    """Finds a pixel of one cut of a source in another, at the nearest edge where that shows another part."""
    (left, top, width, height), (across, down) = other.native, own.source_pixel(x, y)
    column, row = (across + 0.5 - left) * other.columns / width, (down + 0.5 - top) * other.rows / height
    return min(max(int(column), 0), other.columns - 1), min(max(int(row), 0), other.rows - 1)
