"""What the pictures of two sides can settle together, what holds the rest back and the fewest pictures that would settle it."""

from collections.abc import Iterable, Iterator
from typing import Self

import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import CONDITIONS, Frame, Side
from rasm.mahak.views.matching import Matching
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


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
        seen = tuple(
            (own, tuple((frame.side, condition) for frame, beside in ((own, other), (other, own)) if frame.channel is None for condition in CONDITIONS if condition.open(frame, medium, beside)))
            for own, other in matching.pairs
            if not own.crop
        )
        settled = frozenset(attribute for own, doubts in seen for attribute in own.attributes if all(attribute not in condition.holds for _, condition in doubts))
        left = grouped((condition, (side, own.title)) for own, doubts in seen for side, condition in doubts if not settled.issuperset(own.attributes.intersection(condition.holds)))
        unmet = tuple(frame for frame in matching.alone if frame.side is Side.REFERENCE)
        lone = grouped((frame.width is None and medium.scaled, frame.title) for frame in unmet)
        shown = frozenset(attribute for frame in (*(own for own, _ in seen), *(own for own, _, _ in matching.apart), *unmet) for attribute in frame.attributes)
        return cls(
            settled=settled,
            lacking=(
                *(f"{names} differs in {listed(causes)}" for names, causes in dict.fromkeys((own.title, causes) for own, _, causes in matching.apart)),
                *(f"{Side.REFERENCE} states no width in {listed(names)}, so nothing is drawn beside it" if unscaled else f"{Side.CANDIDATE} lacks {listed(names)}" for unscaled, names in lone.items()),
                *(
                    f"{listed(sorted(side for side, _ in held))}: {condition.lacks} in {listed(name for _, name in held)}, which leaves {worded(set(condition.holds) - settled)} open"
                    for condition, held in left.items()
                ),
                *asked(medium, frozenset(Attribute) - shown, thickness=thickness),
            ),
            scope=scoped(own for own, _ in seen),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def asked(medium: Medium, attributes: frozenset[Attribute], /, *, thickness: float | None) -> Iterator[str]:
    """Names the fewest pictures that show some attributes, the one that shows most of them first."""
    taken = (condition for view in medium.views for condition in view.conditions(opaque=thickness is None) if condition.channel is None)
    match max(taken, key=lambda condition: (len(attributes.intersection(condition.shot.attributes)), len(condition.shot.attributes)), default=None):
        case condition if condition is not None and (gained := attributes.intersection(condition.shot.attributes)):
            across = f", {condition.shot.across:g} m across" if condition.shot.across is not None else ""
            yield f"nothing shows {worded(gained)}, which one {'picture' if condition.shot.rate is None else 'clip'} of each side in {'/'.join(condition.names)}{across} would"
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
