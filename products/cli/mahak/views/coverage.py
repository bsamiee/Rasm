"""What the pictures of two sides can settle together, what holds the rest back and the fewest pictures that would settle it."""

from collections.abc import Iterable, Iterator
from enum import StrEnum
from typing import Self

import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Frame, Scale, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import Matching
from rasm.mahak.views.shots import Channel, CROP, Form, STILL
from rasm.records.mappings import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Doubt(StrEnum):
    """Something a picture leaves open that decides how a thing looks, with the attributes it holds back."""

    WIDTH = "no measured width", (Attribute.RELIEF, Attribute.VARIETY, Attribute.DETAIL)
    EXPOSURE = "no card or white that settles exposure", (Attribute.COLOR,)
    LIGHT = "no light named", (Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN)
    LAMPS = "no angles of the lamps", (Attribute.RELIEF, Attribute.SHINE)
    ELEVATION = "no elevation of the camera", (Attribute.RELIEF, Attribute.SHINE)
    DISTANCE = "no distance of the camera", (Attribute.RELIEF, Attribute.SHINE)
    THICKNESS = "no thickness the light crosses", (Attribute.LIGHT_WITHIN,)
    SMALL = f"fewer than {CROP} pixels a side", (Attribute.DETAIL,)
    COARSER = "fewer pixels than the reference", (Attribute.DETAIL,)
    CADENCE = "no cadence", (Attribute.MOTION,)
    SLOWER = "fewer pictures a second than the reference", (Attribute.MOTION,)
    SLOWDOWN = "no word on how far motion is slowed", (Attribute.MOTION,)

    holds: tuple[Attribute, ...]

    def __new__(cls, text: str, holds: tuple[Attribute, ...]) -> Self:
        """Builds a doubt named by what the picture lacks that holds what it decides."""
        member = str.__new__(cls, text)
        member._value_, member.holds = text, holds
        return member


class Coverage(msgspec.Struct, frozen=True, kw_only=True):
    """What a study can settle: the attributes some matched picture shows with nothing left open, what the others lack and how far the claim reaches."""

    settled: frozenset[Attribute] = frozenset()
    lacking: tuple[str, ...] = ()
    scope: str = ""

    @classmethod
    def of(cls, medium: Medium, matching: Matching, /, *, thickness: float | None = None) -> Self:
        """Reads what matched pictures settle, from planned frames as well as finished ones.

        What keeps the candidate from standing beside a picture of the reference is always named. What a picture leaves
        open, and the pictures that would add to it, are named for the attributes nothing else settles.

        Returns:
            Coverage, with nothing lacking only where every attribute is settled and the candidate shows all the reference does.
        """
        seen = tuple((pair, tuple(doubts(medium, *pair))) for pair in matching.pairs if not pair[0].crop)
        settled = frozenset(attribute for (own, _), held in seen for attribute in own.attributes if all(attribute not in doubt.holds for _, doubt in held))
        left = grouped((doubt, (side, own.title)) for (own, _), held in seen for side, doubt in held if not settled.issuperset(own.attributes.intersection(doubt.holds)))
        unmet = tuple(frame for frame in matching.alone if frame.side is Side.REFERENCE)
        lone = grouped((frame.width is None and medium.scaled, frame.title) for frame in unmet)
        shown = frozenset(attribute for frame in (*(own for (own, _), _ in seen), *(own for own, _, _ in matching.apart), *unmet) for attribute in frame.attributes)
        return cls(
            settled=settled,
            lacking=(
                *(f"{names} differs in {listed(causes)}" for names, causes in dict.fromkeys((own.title, causes) for own, _, causes in matching.apart)),
                *(f"{Side.REFERENCE} states no width in {listed(names)}, so nothing is drawn beside it" if unscaled else f"{Side.CANDIDATE} lacks {listed(names)}" for unscaled, names in lone.items()),
                *(f"{listed(sorted(side for side, _ in held))}: {doubt} in {listed(name for _, name in held)}, which leaves {worded(set(doubt.holds) - settled)} open" for doubt, held in left.items()),
                *asked(medium, frozenset(Attribute) - shown, thickness=thickness),
            ),
            scope=scoped(own for (own, _), _ in seen),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def doubts(medium: Medium, own: Frame, other: Frame, /) -> Iterator[tuple[Side, Doubt]]:
    """Names what each side of a pair leaves open, and what the candidate shows less of than the picture beside it."""
    for frame in dict.fromkeys((own, other)):
        yield from ((frame.side, doubt) for doubt in opened(medium, frame))
    limit = own.view.shot.pixels[0] if own.view is not None else STILL
    coarser = other.native[2] > 1.01 * other.columns and max(other.columns, other.rows) < limit
    slower = own.rate is not None and other.rate is not None and own.rate < 0.98 * other.rate
    yield from ((own.side, doubt) for doubt, applies in ((Doubt.COARSER, coarser), (Doubt.SLOWER, slower)) if applies)


def opened(medium: Medium, frame: Frame, /) -> Iterator[Doubt]:
    """Names what neither the producer of a picture states nor its pixels settle. A recording that is itself the real thing brings its own light and exposure."""
    lights = frame.view.shot.lights if frame.view is not None else tuple(Light) if medium is Medium.MATERIAL else ()
    lit = bool(lights) or frame.light is not None
    whole = frame.view is not None and frame.view.shot.whole > 0
    held = {
        Doubt.WIDTH: medium.scaled and (frame.scale is not Scale.STATED if frame.width is not None else not whole),
        Doubt.EXPOSURE: lit and frame.white is None,
        Doubt.LIGHT: len(lights) > 1 and frame.light is None and frame.rig is None,
        Doubt.LAMPS: frame.light in {Light.SUN, Light.STUDIO, Light.RAKING} and frame.rig is None,
        Doubt.ELEVATION: lit and frame.elevation is None,
        Doubt.DISTANCE: frame.slanted and frame.distance is None,
        Doubt.THICKNESS: frame.light is Light.TRANSMITTED and frame.form is not Form.OBJECT and frame.thickness is None,
        Doubt.SMALL: not medium.digitized and min(frame.native[2:]) < CROP,
        Doubt.CADENCE: frame.moving and (frame.rate is None or frame.time is None),
        Doubt.SLOWDOWN: frame.moving and frame.slowdown is None,
    }
    return (doubt for doubt, applies in held.items() if applies and frame.channel is None)


def asked(medium: Medium, attributes: frozenset[Attribute], /, *, thickness: float | None) -> Iterator[str]:
    """Names the fewest pictures that show some attributes, the one that shows most of them first."""
    views = ((view, condition) for view in medium.views for condition in view.shot.asked(thickness) if not isinstance(condition, Channel))
    match max(views, key=lambda held: (len(attributes.intersection(held[0].shot.attributes)), len(held[0].shot.attributes)), default=None):
        case (view, condition) if gained := attributes.intersection(view.shot.attributes):
            across = f", {view.shot.across:g} m across" if view.shot.across is not None else ""
            yield f"nothing shows {worded(gained)}, which one {'picture' if view.shot.rate is None else 'clip'} of each side in {view if condition is None else f'{view}/{condition}'}{across} would"
            yield from asked(medium, attributes - gained, thickness=thickness)
        case _:
            return


def scoped(frames: Iterable[Frame], /) -> str:
    """Says what a claim from some pictures covers: the widths, the finest pixel and the lights."""
    held = tuple(frames)
    widths = sorted(frame.width for frame in held if frame.width is not None)
    finest = min((frame.pitch for frame in held if frame.pitch is not None), default=None)
    lights = tuple(dict.fromkeys(frame.light for frame in held if frame.light is not None))
    return ", ".join((
        *(f"{' to '.join(dict.fromkeys(f'{width:.3g}' for width in (widths[0], widths[-1])))} m across" for _ in widths[:1]),
        *(f"down to {1000.0 * pitch:.2g} mm a pixel" for pitch in (finest,) if pitch is not None),
        *(f"in {listed(names)}" for names in (lights,) if names),
    ))


def worded(attributes: Iterable[Attribute], /) -> str:
    """Names attributes in words, in the order of the rubric."""
    held = frozenset(attributes)
    return listed(attribute.label.casefold() for attribute in Attribute if attribute in held)


def listed(names: Iterable[str], /) -> str:
    """Joins names as a sentence does, each once."""
    *most, last = tuple(dict.fromkeys(names)) or ("",)
    return " and ".join(filter(None, (", ".join(most), last)))
