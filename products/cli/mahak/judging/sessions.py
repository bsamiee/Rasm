"""The questions of a study: one matter to a question, with the few pictures it needs, their sides hidden until every blind answer is in."""

from collections import Counter
from collections.abc import Iterable, Iterator, Mapping
import copy
from functools import cache, partial
from itertools import batched, chain, product, starmap
from pathlib import Path
from typing import Final, get_args, Self

import msgspec
import numpy

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.comparisons.pairs import degraded, Position, Role
from rasm.mahak.comparisons.pictures import displayed, Request, shown
from rasm.mahak.judging.responses import Assessment, Defect, Diagnosis, Difference, Judgment, Preference, Rating, Recognition
from rasm.mahak.rubric.attributes import Attribute, Discrimination, tables
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.matching import RUN, RUNS
from rasm.mahak.views.shots import CROP, WHOLE
from rasm.rasters.files.images import write_codes
from rasm.records.faults import completed, Outcome
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_PREFER: Final = (
    "Left and right show the same subject under the same conditions. Say in one sentence each what shows on the left and on the right. "
    "Then name the side you would rather have for its quality and coherence, or null if you want neither more. "
    f"Last, say which side is a photograph or recording of a real thing, and when you could tell: {', '.join(Discrimination)}. Both can be real and both can be made. "
    f"Write null and '{Discrimination.NOT_AT_ALL}' when you cannot tell."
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
    """One question to a judge who has seen nothing before it: its pictures by their neutral names and the form of its answer.

    Kept from the judge are the position of the candidate, the name of a picture spoiled on purpose and whether the
    question has been asked before. `captions` say what each number shows, and `started` is the answer as far as the
    question settles it, both for the page a person answers on.
    """

    form: type[T]
    question: str
    pictures: Mapping[str, Frame]
    candidate: Position = Position.LEFT
    asked: tuple[tuple[Position, Attribute], ...] = ()
    spoiled: str = ""
    again: bool = False
    captions: tuple[str, ...] = ()
    started: Mapping[str, object] = {}

    @property
    def schema(self) -> Mapping[str, object]:
        """The form of the answer in JSON Schema with every field required, as services ask for it, without the notes this product keeps on its own types."""
        (root,), held = msgspec.json.schema_components((self.form,), ref_template="#/$defs/{name}")

        def plain(node: object, /) -> object:
            match node:
                case {"properties": dict(fields), **rest}:
                    kept = {key: plain(value) for key, value in rest.items() if key not in {"title", "description", "required"}}
                    return {**kept, "properties": {key: plain(value) for key, value in fields.items()}, "required": list(fields)}
                case dict():
                    return {key: plain(value) for key, value in node.items() if key not in {"title", "description", "default"}}
                case list():
                    return list(map(plain, node))
                case _:
                    return node

        parts = {name: plain(part) for name, part in held.items()}
        whole = parts.pop(str(root["$ref"]).rpartition("/")[2])
        return msgspec.convert(whole, dict[str, object]) | ({"$defs": parts} if parts else {})

    def identity(self, *asked: object) -> str:
        """Names it by all an answer follows from, together with who is `asked`, and by neither its number nor its comparison, so that an answer is found again wherever the same question comes up."""
        return content_hash(Session, *asked, self.question, self.schema, {name: frame.identity for name, frame in self.pictures.items()}, self.spoiled, self.again).hex()

    @property
    def matter(self) -> int:
        """The place of its matter among all, in the order a judge answers them."""
        return get_args(Response.__value__).index(self.form) + 1

    def room(self, identity: str, /) -> str:
        """Names the folder a judge finds it in by its matter and an `identity`, so that names come in the order to answer and tell nothing else."""
        return f"{self.matter}-{identity[:12]}"

    def files(self, folder: Path, /) -> Mapping[str, Path]:
        """Where a study keeps each of its pictures, by what the pixels follow from."""
        return {name: folder / f"{content_hash(Frame, frame.identity, name == self.spoiled).hex()}.webp" for name, frame in self.pictures.items()}

    def side(self, position: Position, /) -> Side:
        """Whose pictures stand at a position."""
        return Side.CANDIDATE if position is self.candidate else Side.REFERENCE

    # --- [ANSWERS]

    def flaws(self, answer: Response, /) -> tuple[str, ...]:
        """Names, by its field, what keeps an answer in the right form from answering this question."""

        def placed(defect: Defect, side: Side, /) -> bool:
            frame = self.pictures.get(defect.picture)
            return frame is not None and frame.side is side and defect.located(frame)

        def rated(at: int, rating: Rating, /) -> Iterator[tuple[str, bool]]:
            side, own = self.side(rating.position), self.pictures.get(rating.picture)
            yield f"$.ratings[{at}].picture is no picture of the {rating.position}", own is not None and own.side is side
            yield from ((f"$.ratings[{at}].defects[{nth}] names no loss inside a picture of the {rating.position}", placed(defect, side)) for nth, defect in enumerate(rating.defects))

        claims: Iterable[tuple[str, bool]]
        match answer:
            case Recognition(substance=substance, x=x, y=y):
                (frame,) = self.pictures.values()
                claims = (("$.substance names nothing", bool(substance.strip())), ("$.x and $.y lie outside the picture", 0 <= x < frame.columns and 0 <= y < frame.rows))
            case Preference(real=real, told=told):
                claims = (("$.told contradicts $.real", (real is None) == (told is Discrimination.NOT_AT_ALL)),)
            case Assessment(ratings=ratings):
                given = Counter((rating.position, rating.attribute) for rating in ratings)
                counts = ((f"$.ratings holds {given[key]} ratings for {key[1].label} on the {key[0]}", given[key] == int(key in self.asked)) for key in dict.fromkeys((*self.asked, *given)))
                claims = chain(counts, chain.from_iterable(starmap(rated, enumerate(ratings))))
            case Diagnosis(differences=differences):
                claims = ((f"$.differences[{at}].defect names no loss inside a picture of the {Side.CANDIDATE}", placed(held.defect, Side.CANDIDATE)) for at, held in enumerate(differences))
        return tuple(text for text, holds in claims if not holds)

    def placed(self, comparison: Comparison, answer: T, /) -> T:
        """Places what an answer points at in the pictures of the comparison, which those of its question were cut out of."""

        def spot(frame: Frame, x: int, y: int, /) -> tuple[int, int, float]:
            whole = comparison.pictures[frame.file]
            (left, top, width, height), (across, down) = whole.native, frame.source_pixel(x, y)
            column, row = (across + 0.5 - left) * whole.columns / width, (down + 0.5 - top) * whole.rows / height
            return min(max(int(column), 0), whole.columns - 1), min(max(int(row), 0), whole.rows - 1), frame.native[2] / frame.columns * whole.columns / width

        def traced(defect: Defect, /) -> Defect:
            frame = self.pictures[defect.picture]
            x, y, scale = spot(frame, defect.x, defect.y)
            return copy.replace(defect, picture=frame.file, x=x, y=y, across=max(1, round(defect.across * scale)))

        match answer:
            case Recognition():
                (frame,) = self.pictures.values()
                x, y, _ = spot(frame, answer.x, answer.y)
                return copy.replace(answer, x=x, y=y)
            case Assessment():
                return copy.replace(answer, ratings=tuple(copy.replace(rating, picture=self.pictures[rating.picture].file, defects=tuple(map(traced, rating.defects))) for rating in answer.ratings))
            case Diagnosis():
                return copy.replace(answer, differences=tuple(copy.replace(held, defect=traced(held.defect)) for held in answer.differences))
            case _:
                return answer


class Questions(msgspec.Struct, frozen=True, kw_only=True):
    """Every blind question of a comparison: the substance of each side, each trial by its file, the ratings of each condition and one of those asked `again`, which the first of the pair is."""

    recognitions: tuple[Session[Recognition], ...]
    preferences: Mapping[str, Session[Preference]]
    assessments: tuple[Session[Assessment], ...]
    again: tuple[Session[Assessment], Session[Assessment]] | None = None

    @classmethod
    def of(cls, comparison: Comparison, /) -> Self:
        """Asks for one matter at a time.

        Neither side names the substance of the other, a pair and its swap are apart, as a judge that sees both can
        answer the second from the first, and the question asked again has its sides exchanged, which shows how far a
        judge moves on the same pictures.

        Returns:
            Every question a judge answers before the sides are named.
        """
        conditions = tuple(_conditions(comparison))
        asked = tuple(_assessment(comparison, pairs, run=run) for pairs, run in conditions)
        twice = min(zip(conditions, asked, strict=True), key=lambda row: comparison.draw(f"again {_shown(row[0][0])}").random(), default=None)
        return cls(
            recognitions=tuple(
                Session(
                    form=Recognition,
                    question="Say in one or two sentences what you see in this picture. Then name the physical substance with the most specific ordinary noun you can support, or write 'uncertain'. "
                    "Last, give the center of the one place you would look at closer, in pixels from the top left.",
                    pictures={"picture.webp": fitted(frame)},
                )
                for frame in comparison.neutral
            ),
            preferences={
                pair.file: Session(
                    form=Preference,
                    question=f"{_PREFER}\n\nBoth show {caption}.",
                    pictures={f"{position}.webp": frame for position, frame in zip(Position, both, strict=True)},
                    spoiled=f"{pair.made}.webp" if pair.role is Role.DEGRADED else "",
                    captions=(caption,),
                )
                for pair in comparison.pairs
                for both in ((fitted(comparison.pictures[pair.left]), fitted(comparison.pictures[pair.right])),)
                for caption in (min(both, key=lambda frame: frame.side).description,)
            },
            assessments=asked,
            again=None if twice is None else (twice[1], _assessment(comparison, twice[0][0], run=twice[0][1], again=True)),
        )

    @property
    def blind(self) -> tuple[Session[Recognition] | Session[Preference] | Session[Assessment], ...]:
        """All of them in the order they are asked."""
        return (*self.recognitions, *self.preferences.values(), *self.assessments, *(self.again or ())[1:])


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PICTURES]


def drawn(comparison: Comparison, sessions: Iterable[Session[Response]], folder: Path, /) -> Outcome[None]:
    """Writes the pictures of some questions a folder does not hold yet, each cut out of its source at the size a judge sees and each source read once."""
    lacking = {path: (session.pictures[name], name == session.spoiled) for session in sessions for name, path in session.files(folder).items() if not path.is_file()}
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


def _numbered(comparison: Comparison, frames: Iterable[Frame], /) -> tuple[str, ...]:
    """Says what each number shows without naming a side or a producer."""

    def line(nth: int, frame: Frame, /) -> str:
        whole = comparison.pictures.get(copy.replace(frame, crop=0).file, comparison.pictures[frame.file])
        times = frame.native[2] / frame.columns * whole.columns / whole.native[2]
        return f"{nth}  {frame.description}{f', reduced {times:.2g} times' if times > 1.001 else ''}"

    return tuple(starmap(line, enumerate(frames, 1)))


# --- [RATINGS]


def _conditions(comparison: Comparison, /) -> Iterator[tuple[tuple[tuple[Frame, ...], ...], bool]]:
    """Gathers what one question about ratings shows: a whole with crops of it, several places or maps of one view, or moments of one clip, a run of adjacent ones marked as such."""
    stills = grouped(((pair[0].view, pair[0].view and pair[0].light, pair[0].setting), pair) for pair in comparison.views if not pair[0].moving)
    clips = grouped((pair[0].track, pair) for pair in comparison.views if pair[0].moving)

    def places(pairs: tuple[tuple[Frame, ...], ...], /) -> Iterator[tuple[tuple[Frame, ...], ...]]:
        held = grouped(((pair[0].place, pair[0].channel), pair) for pair in pairs).values()
        yield from (tuple(sorted(group, key=lambda pair: pair[0].crop))[:RUN] for group in held if len(group) > 1)
        yield from batched((group[0] for group in held if len(group) == 1), RUN)

    def moments(pairs: tuple[tuple[Frame, ...], ...], /) -> Iterator[tuple[tuple[tuple[Frame, ...], ...], bool]]:
        ordered = sorted(pairs, key=_moment)
        start, end = _moment(ordered[0]), _moment(ordered[-1])
        spread = (min(ordered, key=lambda pair: abs(_moment(pair) - at)) for at in numpy.linspace(start, end, RUN))
        yield tuple(dict.fromkeys(spread)), False
        draw = comparison.draw(f"crops of {ordered[0][0].match}")
        for first in dict.fromkeys(round(float(at)) for at in numpy.linspace(0, len(ordered) - RUN, RUNS)) if len(ordered) > RUN else ():
            x, y = (int(at) for at in draw.integers((ordered[0][0].columns, ordered[0][0].rows)))
            yield tuple(tuple(around(frame, x, y) for frame in pair) for pair in ordered[first : first + RUN]), True

    yield from ((group, False) for pairs in stills.values() for group in places(pairs))
    yield from chain.from_iterable(map(moments, clips.values()))


def _assessment(comparison: Comparison, pairs: tuple[tuple[Frame, ...], ...], /, *, run: bool = False, again: bool = False) -> Session[Assessment]:
    """Asks for ratings of both sides of some matched pictures, for the attributes they can show between them, and in a `run` of adjacent ones for those that change from one to the next.

    Returns:
        The question, with the candidate on a side drawn by what it shows, and on the other where it is asked `again`.
    """
    positions, seen = tuple(Position)[: len(pairs[0])], frozenset[Attribute]().union(*(pair[0].attributes for pair in pairs))
    attributes = tuple(item for item in Attribute if item in seen and (not run or item in {Attribute.VARIETY, Attribute.DETAIL, Attribute.MOTION}))
    candidate = positions[(int(comparison.draw(_shown(pairs)).integers(len(positions))) + again) % len(positions)]
    pictures = {f"{position}-{nth}.webp": fitted(pair[position is not candidate]) for nth, pair in enumerate(pairs, 1) for position in positions}
    captions = _numbered(comparison, (fitted(pair[0]) for pair in pairs))
    sides = "Left and right are two sources of one subject." if len(positions) > 1 else f"There is one source. Use {candidate} for every rating."
    return Session(
        form=Assessment,
        question="\n\n".join((f"{sides} {_ASSESS}", "\n".join(("The numbers show:", *captions)), comparison.medium.context(attributes), tables(attributes))),
        pictures=pictures,
        candidate=candidate,
        asked=tuple(product(positions, attributes)),
        again=again,
        captions=captions,
        started={
            "ratings": tuple({"position": position, "attribute": attribute, "picture": f"{position}-1.webp", "observation": "", "defects": ()} for attribute in attributes for position in positions)
        },
    )


def _moment(pair: tuple[Frame, ...], /) -> float:
    """When a picture of a clip was taken, by the clock of the side that decides or by its number."""
    frame = pair[-1]
    return float(frame.index or 0) if frame.time is None else frame.time


def _shown(pairs: tuple[tuple[Frame, ...], ...], /) -> str:
    """Names a question about ratings by what it shows."""
    return " ".join(pair[0].match for pair in pairs)


def closer(comparison: Comparison, seen: Mapping[str, Recognition], /) -> tuple[Session[Assessment], ...]:
    """Shows at full size, on both sides, the places a judge picked in wholes it saw reduced."""
    chosen = tuple((pair, spot) for file, spot in seen.items() for pair in comparison.views if any(frame.file == file for frame in pair) and max(pair[0].columns, pair[0].rows) > WHOLE)
    places = tuple(tuple(around(frame, spot.x, spot.y) for frame in pair) for pair, spot in chosen)
    return (_assessment(comparison, places),) if places else ()


@cache
def rubric(medium: Medium, /) -> str:
    """Identifies every word all assessments of a medium share, which a judge's scale is settled on, so one settled on other words stops counting."""
    return content_hash(Session, _ASSESS, medium.context(), tables()).hex()


# --- [REVEALED]


def diagnosis(comparison: Comparison, judgment: Judgment, /) -> Session[Diagnosis] | None:
    """Shows a judge the most severe of its own marks at full size beside the reference, once its blind answers are in, and nothing to one that marked nothing."""
    opposite = {own.file: other for own, other in comparison.matching.pairs}

    def placed(nth: int, mark: Difference, /) -> tuple[Mapping[str, Frame], Difference]:
        defect, name = mark.defect, f"{Side.CANDIDATE}-{nth}.webp"
        own, size = comparison.pictures[defect.picture], max(CROP, round(1.5 * defect.across))
        part, other = around(own, defect.x, defect.y, size), opposite.get(own.file)
        left, top, width, _ = part.native
        x, y = (int((at + 0.5 - corner) * part.columns / width) for at, corner in zip(own.source_pixel(defect.x, defect.y), (left, top), strict=True))
        across = max(1, round(defect.across * own.native[2] / own.columns * part.columns / width))
        shown_place = copy.replace(defect, picture=name, x=min(x, part.columns - 1), y=min(y, part.rows - 1), across=min(across, max(part.columns, part.rows)))
        return {name: part} | ({} if other is None else {f"{Side.REFERENCE}-{nth}.webp": around(other, defect.x, defect.y, size)}), copy.replace(mark, defect=shown_place)

    match tuple(starmap(placed, enumerate(judgment.marks[:RUN], 1))):
        case ():
            return None
        case places:
            marks = tuple(mark for _, mark in places)
    attributes = tuple(dict.fromkeys(mark.attribute for mark in marks))
    captions = _numbered(comparison, (pictures[mark.defect.picture] for pictures, mark in places))
    lines = (
        f"{nth}  {mark.attribute.label}, {held.severity}, {held.across} wide at x {held.x} y {held.y} in {held.picture}: {held.loss}" for nth, mark in enumerate(marks, 1) for held in (mark.defect,)
    )
    return Session(
        form=Diagnosis,
        question="\n\n".join((
            _DIAGNOSE if opposite else f"{_DIAGNOSE}\n\nNo reference is present. Say so where it limits a difference.",
            f"The subject is {comparison.subject}.",
            "\n".join(("The marks:", *lines)),
            "\n".join(("The numbers show:", *captions)),
            comparison.medium.context(attributes),
            tables(attributes),
        )),
        pictures={name: frame for pictures, _ in places for name, frame in pictures.items()},
        captions=captions,
        started={"differences": msgspec.to_builtins(marks), "strengths": ()},
    )
