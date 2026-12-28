"""What a medium still lacks: the views, settings, places and clips a set of frames does not show, named from planned frames and headers alone."""

from collections.abc import Iterable
from itertools import pairwise

import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import differences, Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import Channel, Form, Shot, View
from rasm.mahak.views.windows import shared
from rasm.records.traversal import grouped

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SIDES]


def continuous(frames: tuple[Frame, ...], /, *, seconds: float = 0.0, rate: float = 0.0) -> bool:
    """Whether frames are one clip of moving pictures, by their presentation times and the last frame's duration."""
    times = sorted(frame.time for frame in frames if frame.time is not None)
    held = next((frame.rate for frame in frames if frame.rate is not None), None)
    contents = {frame.content for frame in frames if frame.content}
    return (
        held is not None
        and held >= 0.99 * rate
        and len(times) == len(frames) >= max(2, round(0.99 * seconds * held))
        and len({frame.track for frame in frames}) == 1
        and (len(contents) > 1 or not contents)
        and all(frame.rate == held for frame in frames)
        and all(abs((later - earlier) * held - 1.0) <= 0.05 for earlier, later in pairwise(times))
    )


def covered(shot: Shot, frames: Iterable[Frame], /) -> bool:
    """Whether frames of one view in one condition show it at its scale, from its height and at native size, in every place or over the whole clip."""

    def scaled(frame: Frame, meters: float | None, /) -> bool:
        return meters is None or (frame.width is not None and 0.5 <= frame.width / meters <= 2.0)

    direct = tuple(
        frame
        for frame in frames
        if shot.form in {None, frame.form}
        and frame.columns >= shot.least[0]
        and frame.rows >= shot.least[1]
        and (frame.resolution is None or frame.resolution >= min(shot.least))
        and (shot.elevation is None or (frame.elevation is not None and abs(frame.elevation - shot.elevation) <= 15.0))
    )
    match shot.rate:
        case None:
            stills = tuple(frame for frame in direct if not frame.moving and scaled(frame, shot.across))
            spots = {frame.source or (frame.place, frame.origin) for frame in stills}
            return min(len({frame.place for frame in stills}), len(spots)) >= shot.places
        case rate:
            ordered = sorted(direct, key=lambda frame: frame.time or 0.0)
            return (
                continuous(direct, seconds=shot.seconds, rate=rate)
                and scaled(ordered[0], shot.across)
                and scaled(ordered[-1], shot.closes or shot.across)
                and all((before.width or 0.0) >= (after.width or 0.0) for before, after in pairwise(ordered))
            )


def followed(shot: Shot, reference: tuple[Frame, ...], /) -> Shot:
    """What a clip needs beside a reference: the size, cadence and length of what was recorded, where they fall short of the view's own."""
    match shot.rate, next((frame.rate for frame in reference if frame.rate is not None), None):
        case float(least), float(rate):
            return msgspec.structs.replace(shot, least=(1, 1), rate=min(least, rate), seconds=min(shot.seconds, len(reference) / rate))
        case _:
            return shot


def gaps(medium: Medium, frames: Iterable[Frame], /, *, thickness: float | None = None, reference: Iterable[Frame] = ()) -> tuple[str, ...]:
    """Names each view of a medium that frames of one side do not show, in the condition they lack it in, a clip held to the `reference` it stands beside."""
    shown, real = (grouped(((frame.view, frame.condition), frame) for frame in held if not frame.crop) for held in (frames, reference))
    return tuple(
        _named(view, condition)
        for view in medium.views
        for condition in view.shot.asked(thickness)
        if not covered(followed(view.shot, real.get((view, condition), ())), shown.get((view, condition), ()))
    )


def refused(medium: Medium, frames: Iterable[Frame], /) -> tuple[str, ...]:
    """Names what keeps frames out of every view of a medium, before anything is drawn beside them."""

    def reason(frame: Frame, /) -> str | None:
        match frame:
            case Frame(view=None):
                return "names no view"
            case Frame(view=View() as view) if view not in medium.views:
                return f"{view} is no view of a {medium}"
            case Frame(view=View(shot=shot) as view, condition=condition):
                known = shot.conditions
        match condition:
            case None if known:
                return f"{view} states none of {', '.join(known)}"
            case Light() | Channel() | str() if condition not in known:
                return f"{view} is shown in {', '.join(known)}, not in {condition}"
            case Light.TRANSMITTED if shot.form is Form.PANEL and frame.thickness is None:
                return f"{_named(view, condition)} states no thickness"
            case _ if shot.across is not None and frame.width is None:
                return f"{_named(view, condition)} states no width"
            case _:
                return None

    return tuple(dict.fromkeys(f"{frame.side} {why}" for frame in frames if not frame.crop and (why := reason(frame)) is not None))


# --- [PAIRS]


def opposed(frames: Iterable[Frame], /) -> tuple[tuple[Frame, Frame], ...]:
    """Pairs each candidate frame with the reference taken as it was, both cut to the scale and crop they share."""
    held = tuple(frames)
    references = {frame.match: frame for frame in held if frame.side is Side.REFERENCE}
    return tuple(
        pair
        for own in held
        if own.side is Side.CANDIDATE
        and (real := references.get(own.match)) is not None
        and not (own.source and own.source == real.source)
        and not differences(own, real)
        and (pair := shared(own, real)) is not None
    )


def missing(medium: Medium, frames: Iterable[Frame], /, *, thickness: float | None = None) -> tuple[str, ...]:
    """Names all that keeps two sides from a complete study, from planned frames as well as finished ones.

    Returns:
        Captures no view can use, the views each side lacks, those both hold but cannot show together with what differs, and what a recorded picture leaves open of its exposure, lamps and camera.
    """
    wholes = tuple(frame for frame in frames if not frame.crop)
    sides = grouped((frame.side, frame) for frame in wholes)
    real = sides.get(Side.REFERENCE, ())
    lacking = {side: gaps(medium, held, thickness=thickness, reference=real) for side, held in sides.items()}
    paired = opposed(wholes) if len(sides) == len(Side) else ()
    alone = {name for names in lacking.values() for name in names}
    apart = tuple(name for at, side in enumerate(Side) if len(sides) == len(Side) for name in gaps(medium, (pair[at] for pair in paired), thickness=thickness, reference=real) if name not in alone)

    def reasons(name: str, /) -> str:
        own, real = ({frame.match: frame for frame in sides[side] if frame.view and _named(frame.view, frame.condition) == name} for side in Side)
        found = {item: differences(own[item], real[item]) or (() if shared(own[item], real[item]) else ("scale",)) for item in own.keys() & real.keys()}
        return ", ".join(dict.fromkeys(cause for causes in found.values() for cause in causes)) or "native size or place"

    common = [name for name in lacking.get(Side.CANDIDATE, ()) if name in lacking.get(Side.REFERENCE, ())]
    unsettled = grouped(((frame.side, what), _named(frame.view, frame.condition)) for frame in wholes if frame.view is not None and frame.source for what in frame.unsettled)
    return (
        *refused(medium, (frame for frame in wholes if frame.view is not None)),
        *(f"both sides lack {', '.join(names)}" for names in (common,) if names),
        *(f"{side} lacks {', '.join(names)}" for side, held in lacking.items() if (names := [name for name in held if name not in common])),
        *(f"{name} differs in {reasons(name)}" for name in dict.fromkeys(apart)),
        *(f"{side} leaves {what} open in {', '.join(dict.fromkeys(names))}" for (side, what), names in unsettled.items()),
    )


def _named(view: View, condition: Light | Channel | str | None, /) -> str:
    return "/".join(filter(None, (view, condition)))
