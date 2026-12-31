"""The ten graded attributes, defect severities, discrimination levels, and scoring scale."""

from collections.abc import Iterable, Mapping
from enum import auto
from typing import Final

from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

PASS_GRADE: Final = 9.5
ATTRIBUTE_FLOOR: Final = 9.3
HALF_STEP_LIMIT: Final = 9.0

MAX_TRIALS: Final = 8
CONTEST_PAIRS: Final = 16

SCALE: Final[Mapping[float, str]] = {
    10.0: "Best photograph, or better",
    PASS_GRADE: "Real. The defect needs a search",
    ATTRIBUTE_FLOOR: "Real. The defect needs a hint",
    HALF_STEP_LIMIT: "Real until a second look",
    8.0: "Good render, picked out after a look",
    7.0: "Render, right in most views",
    6.0: "Render, picked out at once",
    5.0: "Plain render of the right thing",
    4.0: "Rough version of the thing. One main trait of the subject is wrong",
    3.0: "Reads as another substance, or as a drawing",
    2.0: "Placeholder with one trace of the attribute",
    1.0: "Attribute is absent, or its map is constant where the real one varies",
}

GRADE_STEPS: Final = tuple(sorted(SCALE.keys() | {half / 2.0 for half in range(2, int(2.0 * HALF_STEP_LIMIT))}))

# --- [TYPES] ----------------------------------------------------------------------------


class Attribute(FieldEnum):
    """One of the ten graded attributes, with its rubric question and anchors at 5, 8, 9, 9.3, 9.5, and 10."""

    COLOR = (
        "C",
        "Hues, values and their neighbors are those of the real thing",
        (
            "Right main hue in one or two flat inks. Units differ by a brightness step, darks are black or gray",
            "Right palette and shares. Hue inside units is thin, or one hue is too strong in several views",
            "Palette, shares and hue inside units match. One patch at 1:1 is too pure, too gray or too even",
            "Palette, shares and hue inside units match. Two small patches need a photograph beside them to be seen",
            "One small patch in one view",
            "Pigment looks mixed by nature at every size. No color is wrong",
        ),
    )
    RELIEF = (
        "R",
        "Shape is right in height and form, from the unit down to the grain",
        (
            "One size of relief, embossed or melted. Faces are flat, edges share one rounding",
            "Right depth and two sizes of relief. Edges or hollows are too soft, too even or too clean",
            "Three sizes, true edges and floors. One form at 1:1 is wrong, such as a pit without a wall",
            "Three sizes, true edges and floors. Two small wrong forms are found under raking light",
            "One small wrong form in one view",
            "A hand would know the substance. Raking light finds true form everywhere",
        ),
    )
    SHINE = (
        "S",
        "Light leaves the skin as it does from the real thing",
        (
            "One gloss everywhere, right on average. Plastic or chalk in a mirrored lamp",
            "Right lobe and right differences between substances. Gloss inside one substance is too even",
            "Gloss varies for its own causes. One area at 1:1 answers the lamp wrongly",
            "Gloss varies for its own causes. Two small wrong areas show while the lamp moves",
            "One small wrong area in one view",
            "A moving lamp reveals polish, grain and wear that no still picture showed",
        ),
    )
    LIGHT_WITHIN = (
        "L",
        "Light enters, scatters, tints and leaves, or is rightly stopped",
        (
            "Light stops at the skin, or a glow lies over everything. Substance reads as painted plaster",
            "Right kind of body and layer. Depth or tint is off by eye in several views",
            "Depth, tint and edge glow are right. One thin or thick part behaves wrongly",
            "Depth, tint and edge glow are right. Two small parts need the light behind them to be seen",
            "One small wrong part in one view",
            "Thickness can be read from the light alone",
        ),
    )
    FORMATION = (
        "F",
        "Parts sit where a cause put them, and all channels tell one event",
        (
            "Right parts in a plausible layout. Parts are cut-outs laid side by side, stains are clouds",
            "Causes can be named for most parts. Some contacts are hard edges or the maps disagree",
            "Every part has a cause. One contact or order of events is wrong at 1:1",
            "Every part has a cause. Two small contacts are wrong",
            "One small wrong contact in one view",
            "A specialist of the trade explains how it was made from the picture alone",
        ),
    )
    VARIETY = (
        "V",
        "No two parts are alike, none is out of place, nothing repeats",
        (
            "Units differ in tone. Their form, marks and spacing are one recipe",
            "Spread is right for size, tone and form. One mark is known again on a second look",
            "Nothing repeats across the widest view. One kind of part varies too little or too much at 1:1",
            "Nothing repeats across the widest view. Two small parts are alike between places",
            "One small pair of like parts",
            "Every place looks picked from another part of one real thing",
        ),
    )
    DETAIL = (
        "D",
        "New true structure appears at each closer view",
        (
            "New structure at 10 cm across. At 1 cm blur, smooth paint or the same noise again",
            "True structure at 10 cm and 1 cm across. 1 mm is soft, or one substance goes blank",
            "True at all three. One substance or edge is thin of detail in one view",
            "True at all three. Two small patches are thin",
            "One small thin patch in one view",
            "Every step closer rewards the viewer, as a macro lens does on the real thing",
        ),
    )
    MOTION = (
        "M",
        "Look holds from far to near, and while light, camera or thing moves",
        (
            "Near and far look like two materials, or edges shimmer through the clip",
            "One material at all distances. Shimmer or a jump shows in a part of the clip",
            "Steady. One range of frames has a visible change at 1:1",
            "Steady. Two small changes are found by stepping frames",
            "One small change found by stepping frames",
            "Film of the real thing, light and distance included",
        ),
    )
    HISTORY = (
        "H",
        "Making, handling, weather and time left their traces",
        (
            "One kind of trace laid evenly, or a mask of dirt that ignores the relief",
            "Making and use both show, at the right places. One trace is stamped or too even",
            "Traces of several ages lie over each other rightly. One trace has no source at 1:1",
            "Traces of several ages lie over each other rightly. Two small traces have no source",
            "One small trace without a source",
            "The picture tells where the thing stood, what it was used for and for how long",
        ),
    )
    BEAUTY = (
        "B",
        "People want it",
        (
            "Correct and dull. Even light, even detail, nobody stops at it",
            "Pleasant in color, light and order. A good photograph is wanted first",
            "Color, light, order and rhythm hold together. One area at 1:1 looks computed",
            "Color, light, order and rhythm hold together. Two small areas look computed",
            "One small area looks computed. It is wanted beside a good photograph",
            "People ask where it can be bought or who took it",
        ),
    )

    question: str
    looks: tuple[str, str, str, str, str, str]

    @property
    def label(self) -> str:
        """Display name of the attribute."""
        return self.name.replace("_", " ").capitalize()


class Severity(FieldEnum):
    """Defect severity from how soon a judge spots it, with score ceilings for 1, 2, or 3+ defects per view."""

    LARGE = auto(), "From the whole picture, before any crop is open", (7.0, 6.0, 5.0)
    MEDIUM = auto(), "In a crop at 1:1, without enlarging", (HALF_STEP_LIMIT, 8.0)
    SMALL = auto(), "After enlarging, or after comparing with the photograph", (PASS_GRADE, ATTRIBUTE_FLOOR, HALF_STEP_LIMIT)

    found: str
    leaves: tuple[float, ...]


class Discrimination(FieldEnum):
    """How soon a judge identifies the real side of a pair, with the score ceiling when most pairs are told."""

    AT_ONCE = "at once", 6.0
    AFTER_A_LOOK = "after a look", 8.0
    NOT_AT_ALL = "not at all", 10.0

    leaves: float


# --- [OPERATIONS] -----------------------------------------------------------------------


def rubric_tables(attributes: Iterable[Attribute] = tuple(Attribute), /) -> str:
    """Markdown tables for the requested attributes, defect severities, and scoring scale."""
    return "\n\n".join((
        markdown_table(("Key", "Attribute", "Question it answers"), ((attribute.value, attribute.label, attribute.question) for attribute in attributes)),
        markdown_table(
            ("Defect", "Found", "Highest grade with one, two, three or more"), ((severity.value, severity.found, ", ".join(f"{grade:g}" for grade in severity.leaves)) for severity in Severity)
        ),
        markdown_table(("Grade", "Reads as"), ((f"{grade:g}", reading) for grade, reading in SCALE.items())),
        f"Half steps are allowed below {HALF_STEP_LIMIT:g}.",
    ))


def markdown_table(head: tuple[str, ...], rows: Iterable[tuple[object, ...]], /) -> str:
    """Pipe-delimited Markdown table from column headings and rows."""
    return "\n".join(f"| {' | '.join(map(str, row))} |" for row in (head, (":-",) * len(head), *rows))
