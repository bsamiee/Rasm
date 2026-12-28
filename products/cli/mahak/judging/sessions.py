"""The questions of a study: one matter to a question, with the few pictures it needs, their sides hidden until every blind answer is in."""

from collections import Counter
from collections.abc import Iterable, Iterator, Mapping
from functools import partial
from itertools import batched, chain, product, starmap
from pathlib import Path
from typing import Final

import msgspec
import numpy

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.comparisons.pairs import degraded, Position, Role
from rasm.mahak.comparisons.pictures import displayed, Request, shown
from rasm.mahak.judging.responses import Assessment, Defect, Diagnosis, Judgment, Preference, Rating, Recognition
from rasm.mahak.rubric.attributes import Attribute, Discrimination, Severity, tables
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.matching import RUN, RUNS
from rasm.mahak.views.shots import CROP, WHOLE
from rasm.rasters.files.images import write_codes
from rasm.records.faults import completed, Outcome
from rasm.records.hashes import content_hash
from rasm.records.mappings import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_RECOGNIZE: Final = (
    "Say in one or two sentences what you see in this picture. Then name the physical substance with the most specific ordinary noun you can support, or write 'uncertain'. "
    "Last, give the center of the one place you would look at closer, in pixels from the top left."
)
_PREFER: Final = (
    "Left and right show the same subject under the same conditions. Say in one sentence each what shows on the left and on the right. "
    "Then name the side you would rather have for its quality and coherence, or null if you want neither more. "
    "Last, say which side is a photograph or recording of a real thing, and whether you could tell at once, after a look, or not at all. Both can be real and both can be made. "
    "Write null and 'not at all' when you cannot tell."
)
_ASSESS: Final = (
    "Pictures with the same number show the same place under the same conditions. A picture marked as reduced holds finer detail than it shows, so use it for what is visible from afar. All others are at full size.\n\n"
    "Return one rating for each side and attribute listed below. Grade each side by itself on the scale at the end. For each rating:\n"
    "1. Name the picture that decides it and say in one or two sentences what shows there.\n"
    "2. List the defects you can see, the most visible first. Give each its picture, its center and width in pixels from the top left of that picture, its severity and what is wrong there. "
    "Count a defect once, though it shows in several pictures or under several attributes. An empty list means you found none.\n"
    "3. Give the grade, or null where these pictures do not show the attribute. In that case say what is missing."
)
_DIAGNOSE: Final = (
    "Files starting with candidate show the thing under study, and those starting with reference show what it is measured against. The same number is the same place. "
    "The grades are settled and cannot change.\n\n"
    "The marks below were made before the sides were known. Look at each place again beside the reference.\n"
    "- Return a difference for every mark the reference bears out, with its picture, its center and width in pixels, and its severity.\n"
    "- Leave out a mark the reference does not bear out.\n"
    "- Add a loss you only see now, where there is one.\n\n"
    "For each difference say what shows on the candidate and on the reference: proportions, scale, and what changes with light or time. "
    "Give the likeliest cause, one other cause, and the observation that would tell the two apart. Suggest no code and no grade. "
    "Then list the strengths of the candidate that should be kept."
)

# --- [TYPES] ----------------------------------------------------------------------------

type Response = Recognition | Preference | Assessment | Diagnosis


class Session[T: Response](msgspec.Struct, frozen=True, kw_only=True):
    """One question to a judge who has seen nothing before it: its pictures by their neutral names, the form of its answer and, kept from the judge, the position of the candidate."""

    name: str
    form: type[T]
    question: str
    pictures: Mapping[str, Frame]
    candidate: Position = Position.LEFT
    asked: tuple[tuple[Position, Attribute], ...] = ()
    spoiled: str = ""

    @property
    def schema(self) -> Mapping[str, object]:
        """The form of the answer in JSON Schema, without the notes this product keeps on its own types."""
        (root,), held = msgspec.json.schema_components((self.form,), ref_template="#/$defs/{name}")

        def plain(node: object, /) -> object:
            match node:
                case dict():
                    return {key: plain(value) for key, value in node.items() if key not in {"title", "description", "default"}}
                case list():
                    return list(map(plain, node))
                case _:
                    return node

        parts = {name: plain(part) for name, part in held.items()}
        whole = parts.pop(str(root["$ref"]).rpartition("/")[2])
        return msgspec.convert(whole, dict[str, object]) | ({"$defs": parts} if parts else {})

    def files(self, folder: Path, /) -> Mapping[str, Path]:
        """Where a study keeps each of its pictures, by what the pixels follow from."""
        return {name: folder / f"{content_hash(Frame, frame.identity, name == self.spoiled).hex()}.webp" for name, frame in self.pictures.items()}

    def lacking(self, folder: Path, /) -> Mapping[Path, tuple[Frame, bool]]:
        """The pictures a study does not hold yet, each with the part of the evidence it shows and whether it is spoiled on purpose."""
        return {path: (self.pictures[name], name == self.spoiled) for name, path in self.files(folder).items() if not path.is_file()}

    # --- [ANSWERS]

    def flaws(self, answer: Response, /) -> tuple[str, ...]:
        """Names, by its field, what keeps an answer in the right form from answering this question."""

        def placed(defect: Defect, stem: str, /) -> bool:
            frame = self.pictures.get(defect.picture)
            return frame is not None and defect.picture.startswith(stem) and defect.located(frame)

        def rated(at: int, rating: Rating, /) -> Iterator[tuple[str, bool]]:
            field = f"$.ratings[{at}]"
            yield f"{field}.picture is no picture of the {rating.position}", rating.picture in self.pictures and rating.picture.startswith(rating.position)
            yield f"{field}.observation says nothing", bool(rating.observation.strip())
            yield from ((f"{field}.defects[{nth}] lies outside the pictures of the {rating.position}", placed(defect, rating.position)) for nth, defect in enumerate(rating.defects))

        claims: Iterable[tuple[str, bool]]
        match answer:
            case Recognition(observation=seen, substance=substance, x=x, y=y):
                (frame,) = self.pictures.values()
                claims = (
                    ("$.observation says nothing", bool(seen.strip())),
                    ("$.substance names nothing", bool(substance.strip())),
                    ("$.x and $.y lie outside the picture", 0 <= x < frame.columns and 0 <= y < frame.rows),
                )
            case Preference(left=left, right=right, real=real, told=told):
                claims = (
                    ("$.left says nothing", bool(left.strip())),
                    ("$.right says nothing", bool(right.strip())),
                    ("$.told contradicts $.real", (real is None) == (told is Discrimination.NOT_AT_ALL)),
                )
            case Assessment(ratings=ratings):
                given = Counter((rating.position, rating.attribute) for rating in ratings)
                counts = ((f"$.ratings holds {given[key]} ratings for {key[1].label} on the {key[0]}", given[key] == int(key in self.asked)) for key in {*self.asked, *given})
                claims = chain(counts, chain.from_iterable(starmap(rated, enumerate(ratings))))
            case Diagnosis(differences=differences):
                claims = ((f"$.differences[{at}].defect lies outside the pictures of the candidate", placed(held.defect, Side.CANDIDATE)) for at, held in enumerate(differences))
        return tuple(text for text, holds in claims if not holds)

    def traced(self, comparison: Comparison, defect: Defect, /) -> Defect:
        """Places a defect in the pixels of the picture its question cut the shown one out of."""
        frame = self.pictures[defect.picture]
        x, y, scale = _traced(comparison, frame, defect.x, defect.y)
        return msgspec.structs.replace(defect, picture=frame.file, x=x, y=y, across=max(1, round(defect.across * scale)))

    def rated(self, comparison: Comparison, rating: Rating, /) -> Rating:
        """Places a rating and its defects in the pictures of the comparison."""
        return msgspec.structs.replace(rating, picture=self.pictures[rating.picture].file, defects=tuple(self.traced(comparison, defect) for defect in rating.defects))

    def pointed(self, comparison: Comparison, seen: Recognition, /) -> tuple[str, Recognition]:
        """Places the spot of a recognition in the picture of the comparison it shows."""
        (frame,) = self.pictures.values()
        x, y, _ = _traced(comparison, frame, seen.x, seen.y)
        return frame.file, msgspec.structs.replace(seen, x=x, y=y)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PICTURES]


def drawn(comparison: Comparison, lacking: Mapping[Path, tuple[Frame, bool]], /) -> Outcome[None]:
    """Writes some pictures, each cut out of its source at the size a judge sees and each source read once."""
    spoiled = (displayed(frame, comparison.source(frame)).map(degraded).bind(partial(write_codes, path)) for path, (frame, ruined) in lacking.items() if ruined)
    return completed(spoiled).bind(lambda _: shown(Request(frame, comparison.source(frame), path) for path, (frame, ruined) in lacking.items() if not ruined))


def fitted(frame: Frame, /) -> Frame:
    """Averages a picture down to the longest edge every judge takes whole, so no client reduces it out of sight."""
    share = min(1.0, WHOLE / max(frame.columns, frame.rows))
    return frame if share == 1.0 else frame.cut((0.0, 0.0, frame.columns, frame.rows), (max(1, round(frame.columns * share)), max(1, round(frame.rows * share))))


def around(frame: Frame, x: int, y: int, size: int = CROP, /) -> Frame:
    """The neighborhood of a pixel at full size, or the whole picture where it is smaller."""
    left, top, side = frame.region(x, y, size)
    return frame if (side, side) == (frame.columns, frame.rows) else fitted(frame.cut((left, top, side, side), (side, side)))


def _traced(comparison: Comparison, frame: Frame, x: int, y: int, /) -> tuple[int, int, float]:
    """The pixel of the comparison's picture under a pixel of a part shown of it, and how many of them one shown pixel spans."""
    whole = comparison.pictures[frame.file]
    (left, top, width, height), (across, down) = whole.native, frame.source_pixel(x, y)
    column, row = (across + 0.5 - left) * whole.columns / width, (down + 0.5 - top) * whole.rows / height
    return min(max(int(column), 0), whole.columns - 1), min(max(int(row), 0), whole.rows - 1), frame.native[2] / frame.columns * whole.columns / width


def _numbered(comparison: Comparison, frames: Iterable[Frame], /) -> str:
    """Lists what each number shows without naming a side or a producer."""

    def line(nth: int, frame: Frame, /) -> str:
        whole = comparison.pictures.get(msgspec.structs.replace(frame, crop=0).file, comparison.pictures[frame.file])
        times = frame.native[2] / frame.columns * whole.columns / whole.native[2]
        return f"{nth}  {frame.description}{f', reduced {times:.2g} times' if times > 1.001 else ''}"

    return "\n".join(starmap(line, enumerate(frames, 1)))


# --- [BLIND]


def recognitions(comparison: Comparison, /) -> tuple[Session[Recognition], ...]:
    """Asks for the substance of each side in a question of its own, so neither names the other."""
    return tuple(Session(name=f"1-recognition-{at}", form=Recognition, question=_RECOGNIZE, pictures={"picture.webp": fitted(frame)}) for at, frame in enumerate(comparison.neutral, 1))


def preferences(comparison: Comparison, /) -> Mapping[str, Session[Preference]]:
    """Asks about each trial alone, by its file, as a judge that sees a pair and its swap together can answer the second from the first."""

    def asked(at: int, frames: tuple[Frame, Frame], spoiled: str, /) -> Session[Preference]:
        return Session(
            name=f"2-preference-{at:02}",
            form=Preference,
            question=f"{_PREFER}\n\nBoth show {fitted(frames[0]).description}.",
            pictures={f"{position}.webp": fitted(frame) for position, frame in zip(Position, frames, strict=True)},
            spoiled=spoiled,
        )

    return {
        pair.file: asked(at, (comparison.pictures[pair.left], comparison.pictures[pair.right]), f"{pair.made}.webp" if pair.role is Role.DEGRADED else "")
        for at, pair in enumerate(comparison.pairs, 1)
    }


def assessments(comparison: Comparison, /) -> tuple[Session[Assessment], ...]:
    """Asks for ratings one condition at a time: a whole with crops of it, several places or maps of one view, or moments of one clip."""
    stills = grouped(((pair[0].view, pair[0].view and pair[0].light, pair[0].setting), pair) for pair in comparison.views if not pair[0].moving)
    clips = grouped((pair[0].track, pair) for pair in comparison.views if pair[0].moving)

    def places(pairs: tuple[tuple[Frame, ...], ...], /) -> Iterator[tuple[tuple[Frame, ...], ...]]:
        held = grouped(((pair[0].place, pair[0].channel), pair) for pair in pairs).values()
        yield from (tuple(sorted(group, key=lambda pair: pair[0].crop))[:RUN] for group in held if len(group) > 1)
        yield from batched((group[0] for group in held if len(group) == 1), RUN)

    def moments(pairs: tuple[tuple[Frame, ...], ...], /) -> Iterator[tuple[bool, tuple[tuple[Frame, ...], ...]]]:
        ordered = sorted(pairs, key=_moment)
        start, end = _moment(ordered[0]), _moment(ordered[-1])
        spread = (min(ordered, key=lambda pair: abs(_moment(pair) - at)) for at in numpy.linspace(start, end, RUN))
        yield False, tuple(dict.fromkeys(spread))
        draw = comparison.draw(f"crops of {ordered[0][0].match}")
        for first in dict.fromkeys(round(float(at)) for at in numpy.linspace(0, len(ordered) - RUN, RUNS)) if len(ordered) > RUN else ():
            x, y = (int(at) for at in draw.integers((ordered[0][0].columns, ordered[0][0].rows)))
            yield True, tuple(tuple(around(frame, x, y) for frame in pair) for pair in ordered[first : first + RUN])

    conditions = chain(((False, group) for pairs in stills.values() for group in places(pairs)), chain.from_iterable(map(moments, clips.values())))
    return tuple(assessment(comparison, f"3-assessment-{at:02}", group, _visible((pair[0] for pair in group), run=run)) for at, (run, group) in enumerate(conditions, 1))


def assessment(comparison: Comparison, name: str, pairs: tuple[tuple[Frame, ...], ...], attributes: tuple[Attribute, ...], /) -> Session[Assessment]:
    """Asks for ratings of both sides of some matched pictures, the candidate on a side drawn for this question."""
    positions = tuple(Position)[: len(pairs[0])]
    candidate = positions[int(comparison.draw(name).integers(len(positions)))]
    sides = "Left and right are two sources of one subject." if len(positions) > 1 else "There is one source. Use left for every rating."
    return Session(
        name=name,
        form=Assessment,
        question="\n\n".join((f"{sides} {_ASSESS}", f"The numbers show:\n{_numbered(comparison, (fitted(pair[0]) for pair in pairs))}", comparison.medium.context(attributes), tables(attributes))),
        pictures={f"{position}-{nth}.webp": fitted(pair[position is not candidate]) for nth, pair in enumerate(pairs, 1) for position in positions},
        candidate=candidate,
        asked=tuple(product(positions, attributes)),
    )


def _moment(pair: tuple[Frame, ...], /) -> float:
    """When a picture of a clip was taken, by the clock of the side that decides or by its number."""
    frame = pair[-1]
    return float(frame.index or 0) if frame.time is None else frame.time


def _visible(frames: Iterable[Frame], /, *, run: bool = False) -> tuple[Attribute, ...]:
    """The attributes some pictures can show between them, and in a `run` of adjacent ones those that change from one to the next."""
    held = frozenset[Attribute]().union(*(frame.attributes for frame in frames))
    return tuple(item for item in Attribute if item in held and (not run or item in {Attribute.VARIETY, Attribute.DETAIL, Attribute.MOTION}))


def repeated(comparison: Comparison, sessions: tuple[Session[Assessment], ...], /) -> tuple[Session[Assessment], Session[Assessment]] | None:
    """Pairs one question with itself, asked again with its sides exchanged, which shows how far a judge moves on the same pictures."""
    match sessions:
        case ():
            return None
        case _:
            first = sessions[int(comparison.draw("repeat").integers(len(sessions)))]
    turned = dict(zip(Position, reversed(Position), strict=True)) if len({position for position, _ in first.asked}) > 1 else {position: position for position in Position}
    names = {name: f"{turned[Position(position)]}-{rest}" for name in first.pictures for position, _, rest in (name.partition("-"),)}
    again = msgspec.structs.replace(first, name="4-repeat", pictures=dict(sorted((names[name], frame) for name, frame in first.pictures.items())), candidate=turned[first.candidate])
    return first, again


def closer(comparison: Comparison, seen: Mapping[str, Recognition], /) -> tuple[Session[Assessment], ...]:
    """Shows at full size, on both sides, the places a judge picked in wholes it saw reduced."""
    chosen = tuple((pair, spot) for file, spot in seen.items() for pair in comparison.views if file in {frame.file for frame in pair} and max(pair[0].columns, pair[0].rows) > WHOLE)
    places = tuple(tuple(around(frame, spot.x, spot.y) for frame in pair) for pair, spot in chosen)
    return (assessment(comparison, "5-closer", places, _visible(pair[0] for pair in places)),) if places else ()


def wording(medium: Medium, /) -> str:
    """Every word all assessments of a medium share, which a judge's scale is settled on."""
    return f"{_ASSESS}\n\n{medium.context()}\n\n{tables()}"


# --- [REVEALED]


def diagnosis(comparison: Comparison, judgment: Judgment, /) -> tuple[Session[Diagnosis], tuple[tuple[Attribute, Defect], ...]] | None:
    """Shows a judge its own most severe marks at full size beside the reference, once its blind answers are in.

    Returns:
        The question with the marks it shows, or None for a judge that marked nothing.
    """
    severities = tuple(Severity)
    marks = sorted(((severities.index(defect.severity), rating.score or 0.0, defect.picture, defect.x, defect.y), rating.attribute, defect) for rating in judgment.ratings for defect in rating.defects)
    chosen = tuple(group[0] for group in grouped((rank[2:], (attribute, defect)) for rank, attribute, defect in marks).values())[:RUN]
    if not chosen:
        return None
    opposite = {own.file: other for own, other in comparison.matched}

    def placed(nth: int, attribute: Attribute, defect: Defect, /) -> tuple[Mapping[str, Frame], str]:
        own = comparison.pictures[defect.picture]
        size = max(CROP, round(1.5 * defect.across))
        part = around(own, defect.x, defect.y, size)
        other = opposite.get(own.file)
        left, top, width, _ = part.native
        x, y = ((at + 0.5 - corner) * part.columns / width for at, corner in zip(own.source_pixel(defect.x, defect.y), (left, top), strict=True))
        pictures = {f"{Side.CANDIDATE}-{nth}.webp": part} | ({} if other is None else {f"{Side.REFERENCE}-{nth}.webp": around(other, defect.x, defect.y, size)})
        return pictures, f"{nth}  {attribute.label}, {defect.severity}, at x {x:.0f} y {y:.0f} in {Side.CANDIDATE}-{nth}.webp: {defect.loss}"

    parts = tuple(placed(nth, *mark) for nth, mark in enumerate(chosen, 1))
    pictures = {name: frame for held, _ in parts for name, frame in held.items()}
    lead = _DIAGNOSE if opposite else f"{_DIAGNOSE}\n\nNo reference is present. Say so where it limits a difference."
    question = "\n\n".join((
        lead,
        f"The subject is {comparison.subject}.",
        "The marks:\n" + "\n".join(text for _, text in parts),
        f"The numbers show:\n{_numbered(comparison, (held[f'{Side.CANDIDATE}-{nth}.webp'] for nth, (held, _) in enumerate(parts, 1)))}",
        comparison.medium.context(dict.fromkeys(attribute for attribute, _ in chosen)),
        tables(dict.fromkeys(attribute for attribute, _ in chosen)),
    ))
    return Session(name="6-diagnosis", form=Diagnosis, question=question, pictures=pictures), chosen
