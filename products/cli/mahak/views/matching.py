"""Frame pairing, scale alignment, clip sampling, and rubric coverage."""

from collections.abc import Iterable, Iterator, Mapping
import copy
from functools import reduce
from itertools import chain
import math
from typing import Final, Self

from expression import option
import msgspec
import numpy

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Factor, Frame, Side, width_range_text
from rasm.mahak.views.shots import CROP_SIZE
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

CLIP_RUN: Final = 5
CLIP_RUNS: Final = 3

# --- [TYPES] ----------------------------------------------------------------------------


class Matching(msgspec.Struct, frozen=True, kw_only=True):
    """Matched frame pairs, conflicting pairs kept apart, and unmatched reference tracks."""

    pairs: tuple[tuple[Frame, Frame], ...] = ()
    apart: tuple[tuple[Frame, Frame, tuple[str, ...]], ...] = ()
    alone: tuple[Frame, ...] = ()

    @classmethod
    def of(cls, frames: Iterable[Frame], called: Mapping[str, str] = {}, /) -> Self:
        """The closest available track wins. Source order breaks ties."""
        sides = grouped((frame.side, frame) for frame in frames)
        made, real = (group_tracks(sides.get(side, ())) for side in Side)

        def paired(held: tuple[dict[int, int], frozenset[int]], row: tuple[int, ...], /) -> tuple[dict[int, int], frozenset[int]]:
            partners, used = held
            *_, own, other = row
            return held if own in partners or other in used else ({**partners, own: other}, used | {other})

        def unlike(own: Frame, other: Frame, /) -> Iterator[tuple[int, ...]]:
            view, light, channel, setting, place, moving, crop = (first != second for first, second in zip(own.track_key, other.track_key, strict=True))
            anywhere, lit = None in {own.view, other.view}, light and "" not in {own.light, other.light}
            if not (channel or moving or (not anywhere and (view or setting or place or crop or lit))):
                yield view + light + setting + crop, called.get(own.source) != called.get(other.source), place, len(own.differences(other))

        def timed(own: tuple[Frame, ...], other: tuple[Frame, ...], /) -> Iterator[tuple[Frame, Frame]]:
            first, second, colored = own[0], other[0], any(frame.gray is None for frame in other)
            if not first.is_clip or Factor.CADENCE in first.unknown | second.unknown:
                slower = first.rate
                candidates, reference = (tuple((float(frame.index), frame) for frame in track) for track in (own, other))
            else:
                slower, step = min(first.rate, second.rate), max(1, round(second.rate / first.rate))
                candidates, reference = (tuple((frame.time * slower, frame) for frame in track) for track in (own, other[::step]))
            for at, frame in sample_clip_frames(tuple(pair for pair in reference if pair[0] <= candidates[-1][0] + 0.5)):
                time, near = min(candidates, key=lambda pair: abs(pair[0] - at))
                if abs(time - at) <= 0.5:
                    gray = None if colored else frame.gray
                    yield copy.replace(near, rate=slower, gray=gray), copy.replace(frame, gray=gray)

        ranked = sorted((*apart, at, nth) for at, own in enumerate(made) for nth, other in enumerate(real) for apart in unlike(own[0], other[0]))
        partners, used = reduce(paired, ranked, (dict[int, int](), frozenset[int]()))
        met = tuple((made[own], real[other], made[own][0].differences(real[other][0])) for own, other in partners.items())
        beside = (pair for own, other, apart in met if not apart for pair in timed(own, other))
        return cls(
            pairs=tuple(align_frame_pair(own, other) for own, other in beside if (own.source != other.source or not own.source) and not own.differences(other)),
            apart=tuple((own[0], other[0], apart) for own, other, apart in met if apart),
            alone=tuple(track[0] for at, track in enumerate(real) if at not in used),
        )


class Coverage(msgspec.Struct, frozen=True, kw_only=True):
    """Attributes settled by matched pairs, remaining gaps, and scope summary."""

    settled: frozenset[Attribute] = frozenset()
    lacking: tuple[str, ...] = ()
    scope: str = ""

    @classmethod
    def of(cls, medium: Medium, matching: Matching, called: Mapping[str, str] = {}, /) -> Self:
        """An attribute stays open until at least one matched view can settle it."""

        def titled(frame: Frame, /) -> str:
            return "/".join(frame.names) or ("the clip" if frame.is_clip else called.get(frame.source, "a picture"))

        def limits(own: Frame, other: Frame, /) -> dict[Attribute, str]:
            unknown = own.unknown | other.unknown
            rows = (
                (medium.uses_physical_scale and not own.shot.sheet_repeats and Factor.WIDTH in unknown, "no width", (Attribute.RELIEF, Attribute.VARIETY, Attribute.DETAIL)),
                (medium.uses_controlled_lighting and min(*own.source_bounds[2:], *other.source_bounds[2:]) < CROP_SIZE, f"fewer than {CROP_SIZE} pixels a side", (Attribute.DETAIL,)),
                (other.reduction > 1.01 and max(other.size) < own.shot.pixels[0], "fewer pixels than the reference", (Attribute.DETAIL,)),
                (Factor.CADENCE not in unknown and own.rate < 0.98 * other.rate, "fewer pictures a second than the reference", (Attribute.MOTION,)),
                (other.gray is not None, "black and white reference", (Attribute.COLOR,)),
            )
            return {attribute: reason for applies, reason, attributes in rows if applies for attribute in attributes}

        whole = tuple((own, other) for own, other in matching.pairs if not own.crop)
        seen = tuple((own.attributes, limits(own, other)) for own, other in whole)
        settled = frozenset(attribute for shown, held in seen for attribute in shown.difference(held))
        reasons = grouped((why, item) for shown, held in seen for item, why in held.items() if item not in settled and (item in shown or item is Attribute.COLOR))
        absent = frozenset(Attribute).difference(settled, *reasons.values())
        lone = grouped((medium.uses_physical_scale and Factor.WIDTH in frame.unknown, titled(frame)) for frame in matching.alone)
        finest = option.of_optional(min((1000.0 * pitch for frame, _ in whole if (pitch := frame.pitch) is not None), default=None))
        lights = _join_names(own.light for own, other in whole if Factor.LIGHT not in own.uncertain_factors | other.uncertain_factors)
        return cls(
            settled=settled,
            lacking=(
                *(f"both sides differ in {_join_names(causes)}, in {names}" for names, causes in dict.fromkeys((titled(own), causes) for own, _, causes in matching.apart)),
                *(f"{Side.CANDIDATE} shows nothing beside {_join_names(names)} of the {Side.REFERENCE}{', which states no width' if unscaled else ''}" for unscaled, names in lone.items()),
                *(f"{format_attributes(held)} open ({reason})" for reason, held in reasons.items()),
                *((f"no matched picture shows {format_attributes(absent)}",) if absent else ()),
            ),
            scope=", ".join(filter(None, (width_range_text(frame for frame, _ in whole), finest.map("down to {:.2g} mm a pixel".format).default_value(""), lights and f"in {lights}"))),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def group_tracks(frames: Iterable[Frame], /) -> tuple[tuple[Frame, ...], ...]:
    """Groups frames into chronological still or clip tracks, interpolating light sweeps and camera approaches."""

    def animate(track: tuple[Frame, ...], /) -> tuple[Frame, ...]:
        shot, start, lasts = track[0].shot, track[0].time, track[-1].time - track[0].time
        if not lasts or (shot.light_sweep_deg, shot.end_width_ratio) == (0.0, 1.0) or len({(frame.rig, frame.width) for frame in track}) > 1:
            return track
        shares = ((frame, (frame.time - start) / lasts) for frame in track)
        return tuple(copy.replace(frame, rig=frame.rig.turned(math.radians(shot.light_sweep_deg * share)), width=frame.width * shot.end_width_ratio**share) for frame, share in shares)

    return tuple(animate(tuple(sorted(track, key=lambda frame: (frame.time, frame.index)))) for track in grouped((frame.track_key, frame) for frame in frames).values())


def sample_clip_frames[T](pictures: tuple[T, ...], /) -> tuple[T, ...]:
    """Selects consecutive runs of `CLIP_RUN` frames with single bridge frames between runs."""
    if len(pictures) < CLIP_RUNS * (CLIP_RUN + 1):
        return pictures
    starts = (round(float(at)) for at in numpy.linspace(0, len(pictures) - CLIP_RUN, 2 * CLIP_RUNS - 1))
    return tuple(pictures[at] for at in sorted({start + step for nth, start in enumerate(starts) for step in range(1 if nth % 2 else CLIP_RUN)}))


def align_frame_pair(first: Frame, second: Frame, /) -> tuple[Frame, Frame]:
    """Crops and downsamples two frames to their shared physical extent, coarser pitch, and oblique horizon."""
    unscaled = Factor.WIDTH in first.unknown | second.unknown
    own, other = (copy.replace(frame, width=1.0, unknown=frame.unknown | {Factor.WIDTH}) if unscaled else frame for frame in (first, second))
    wide, high = (min(spans) for spans in zip(own.extent, other.extent, strict=True))
    columns = max(1, math.floor(wide * min(frame.columns / frame.width for frame in (own, other)) + 1e-6))
    rows = max(1, round(columns * high / wide))

    def cut(frame: Frame, /) -> Frame:
        density = frame.columns / frame.width
        exact = abs(wide * density / columns - 1.0) < 0.005 and frame.columns >= columns and frame.rows >= rows
        width, height = min(wide * density, frame.columns), min(high * density, frame.rows)
        region = ((frame.columns - columns) // 2.0, (frame.rows - rows) // 2.0, columns, rows) if exact else ((frame.columns - width) / 2.0, (frame.rows - height) / 2.0, width, height)
        return frame if region[2:] == frame.size == (columns, rows) else frame.cropped(region, (columns, rows))

    first, second = cut(own), cut(other)
    top = min(rows - 1, max(math.ceil(rows * frame.horizon_rows / frame.rows) for frame in (own, other)))
    seen = (0, top, columns, rows - top), (columns, rows - top)
    return (first.cropped(*seen), second.cropped(*seen)) if top else (first, second)


def sample_crop_boxes(width: int, height: int, count: int, seed: int, /, *, size: int = CROP_SIZE) -> Iterator[tuple[int, int, int]]:
    """Yields `count` disjoint square `(x, y, side)` boxes within `(width, height)`."""
    columns, rows = max(((across, math.ceil(count / across)) for across in range(1, count + 1)), key=lambda grid: min(width // grid[0], height // grid[1]))
    wide, high = width // columns, height // rows
    side = min(wide, high, size)
    draw = numpy.random.default_rng([seed, size])
    cells = draw.permutation(columns * rows)[:count]
    offsets = draw.integers((wide - side + 1, high - side + 1), size=(count, 2))
    return ((int(index % columns * wide + x), int(index // columns * high + y), side) for index, (x, y) in zip(cells, offsets, strict=True) if side > 0)


def crop_view_alike[P: tuple[Frame, ...]](view: P, seed: int, /, *asked: tuple[int, int]) -> Iterator[P]:
    """Crops every frame in `view` at identical disjoint squares, numbered from 1."""
    squares = chain.from_iterable(sample_crop_boxes(*view[0].size, count, seed, size=size) for count, size in asked)
    return (type(view)(frame.cropped((x, y, size, size), (min(size, CROP_SIZE), min(size, CROP_SIZE)), crop=nth) for frame in view) for nth, (x, y, size) in enumerate(squares, 1))


def format_attributes(attributes: Iterable[Attribute], /) -> str:
    """Formats attribute labels in rubric order."""
    held = frozenset(attributes)
    return _join_names(attribute.label.casefold() for attribute in Attribute if attribute in held)


def _join_names(names: Iterable[str], /) -> str:
    *most, last = tuple(dict.fromkeys(names)) or ("",)
    return " and ".join(filter(None, (", ".join(most), last)))
