"""The questions of a study, one matter to each with the few pictures it needs and the sides hidden until every blind answer is in, and the forms of their answers."""

from bisect import bisect
from collections import Counter
from collections.abc import Iterable, Iterator, Mapping
import copy
from functools import cache
from itertools import batched, product, starmap
import math
from pathlib import Path
from typing import Annotated, Final

import msgspec
import numpy

from rasm.mahak.comparisons.comparison import Comparison, mixed, Pair, Position, Role
from rasm.mahak.rubric.attributes import Attribute, Discrimination, Severity, GRADE_STEPS, rubric_tables
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import ImageCodes, visit_frames
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import CLIP_RUN, CLIP_RUNS
from rasm.mahak.views.shots import CROP_SIZE, View, WHOLE_SIZE
from rasm.rasters.files.images import write_codes
from rasm.records.faults import Outcome
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_ASSESS: Final = (
    "Pictures with the same number show the same place under the same conditions. A picture marked as reduced holds finer detail than it shows, so use it for what is visible from afar. All others are at full size.\n\n"
    "Return one rating for each side and attribute listed below. Grade each side by itself on the scale at the end. For each rating:\n"
    "1. Name the picture that decides it and say in one or two sentences what shows there.\n"
    "2. List the defects you can see, the most visible first. Give each its picture, its center and width in pixels from the top left of that picture, its severity and what is wrong there. "
    "Count a defect once, though it shows in several pictures or under several attributes. An empty list means you found none.\n"
    "3. Give the grade, or null where these pictures do not show the attribute. In that case say what is missing."
)

# --- [TYPES] ----------------------------------------------------------------------------

# --- [ANSWERS]

type Answer = Recognition | Preference | Assessment | Diagnosis


class Defect(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A visible loss, its center and width in pixels from the top left of a picture."""

    picture: str
    x: int
    y: int
    across: int
    severity: Severity
    loss: str

    def moved(self, own: Frame, other: Frame, name: str, /) -> "Defect":
        """The same loss in another cut of its source, under the name of that picture."""
        x, y = own.map_pixel_to(other, self.x, self.y)
        across = round(self.across * own.reduction / other.reduction)
        return copy.replace(self, picture=name, x=x, y=y, across=min(max(1, across), max(other.size)))

    def touches(self, other: "Defect", pictures: Mapping[str, Frame], /) -> bool:
        """Whether two defects meet in the source both their pictures were cut out of."""
        own, beside = pictures[self.picture], pictures[other.picture]
        apart = math.dist(own.source_pixel(self.x, self.y), beside.source_pixel(other.x, other.y))
        reach = self.across * own.reduction + other.across * beside.reduction
        return (own.source, own.index) == (beside.source, beside.index) and apart <= reach / 2.0


class Recognition(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """The substance of one picture and the place to look at closer."""

    observation: str
    substance: str
    x: int
    y: int


class Preference(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """What shows on each side of one pair, the side wanted and the one that shows a real thing, None for neither."""

    left: str
    right: str
    wanted: Position | None
    real: Position | None
    told: Discrimination


class Rating(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """One attribute of one side, its grade None where the pictures do not show it."""

    position: Position
    attribute: Attribute
    picture: str
    observation: str
    defects: tuple[Defect, ...]
    grade: Annotated[float, msgspec.Meta(ge=1.0, le=10.0)] | None

    @property
    def score(self) -> float | None:
        """The step of the scale at or below its grade and what its defects leave of it."""
        found = Counter(defect.severity for defect in self.defects)
        leaves = (severity.leaves[min(count, len(severity.leaves)) - 1] for severity, count in found.items())
        return None if self.grade is None else GRADE_STEPS[max(bisect(GRADE_STEPS, min((self.grade, *leaves)) + 1e-9) - 1, 0)]


class Assessment(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """The ratings of both sides in one condition."""

    ratings: tuple[Rating, ...]


class Difference(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A defect of the candidate beside the reference, with its likely cause, another one, and what would tell them apart."""

    attribute: Attribute
    defect: Defect
    candidate: str
    reference: str
    cause: str
    alternative: str
    test: str


class Diagnosis(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """The differences a judge bears out with the sides named, and the strengths to keep."""

    differences: tuple[Difference, ...]
    strengths: tuple[str, ...]


# --- [QUESTIONS]


class Session(msgspec.Struct, frozen=True, kw_only=True):
    """One question to a judge who has seen nothing before it. Kept from the judge are what it is `about`, the position of the candidate, the picture spoiled on purpose and whether it comes `again`."""

    form: type[Answer]
    question: str
    pictures: Mapping[str, Frame]
    about: str = ""
    candidate: Position = Position.LEFT
    asked: tuple[tuple[Position, Attribute], ...] = ()
    spoiled: str = ""
    again: bool = False
    marks: tuple[Difference, ...] = ()
    captions: tuple[str, ...] = ()

    def identity(self, *asked: object) -> str:
        """Names it by all an answer follows from and by who is `asked`, never by its comparison, so that an answer serves wherever the question comes up."""
        return content_hash(Session, *asked, self.question, schema(self.form), {name: frame.identity for name, frame in self.pictures.items()}, self.spoiled, self.again).hex()

    def files(self, study: Path, /) -> Mapping[str, Path]:
        """Where the folder of a study keeps its pictures."""
        return {name: study / "pictures" / f"{content_hash(Frame, frame.identity, name == self.spoiled).hex()}.webp" for name, frame in self.pictures.items()}

    @property
    def sides(self) -> Mapping[Position | None, Side]:
        """Whose pictures stand at each position."""
        return {position: Side.CANDIDATE if position is self.candidate else Side.REFERENCE for position in Position}

    def traced(self, defect: Defect, comparison: Comparison, /) -> Defect:
        """The same defect in the picture of the comparison its own was cut out of."""
        own = self.pictures[defect.picture]
        return defect.moved(own, comparison.pictures[own.file], own.file)

    def flaws(self, answer: Answer, /) -> Iterator[tuple[bool, str]]:
        """States what would keep an answer in the right form from being one to this question, by its field, with whether it does."""
        sizes = {(name, frame.side): frame.size for name, frame in self.pictures.items()}

        def stray(defect: Defect, side: Side, /) -> bool:
            columns, rows = sizes.get((defect.picture, side), (0, 0))
            return not (0 <= defect.x < columns and 0 <= defect.y < rows and 0 < defect.across <= max(columns, rows) and defect.loss.strip())

        match answer:
            case Recognition(substance=substance, x=x, y=y):
                ((columns, rows),) = sizes.values()
                yield not substance.strip(), "$.substance names nothing"
                yield not (0 <= x < columns and 0 <= y < rows), "$.x and $.y lie outside the picture"
            case Preference(real=real, told=told):
                yield (real is None) != (told is Discrimination.NOT_AT_ALL), "$.told contradicts $.real"
            case Assessment(ratings=ratings):
                given = Counter((rating.position, rating.attribute) for rating in ratings)
                for key in dict.fromkeys((*self.asked, *given)):
                    yield given[key] != int(key in self.asked), f"$.ratings holds {given[key]} ratings for {key[1].label} on the {key[0]}"
                for at, rating in enumerate(ratings):
                    side = self.sides[rating.position]
                    yield (rating.picture, side) not in sizes, f"$.ratings[{at}].picture is no picture of the {rating.position}"
                    yield from ((stray(defect, side), f"$.ratings[{at}].defects[{nth}] names no loss inside a picture of the {rating.position}") for nth, defect in enumerate(rating.defects))
            case Diagnosis(differences=differences):
                yield from ((stray(held.defect, Side.CANDIDATE), f"$.differences[{at}].defect names no loss inside a picture of the {Side.CANDIDATE}") for at, held in enumerate(differences))


# --- [OPERATIONS] -----------------------------------------------------------------------


def stated(rows: Iterable[tuple[object, str]], /) -> tuple[str, ...]:
    """Keeps what is said by the rules that apply."""
    return tuple(said for applies, said in rows if applies)


# --- [BLIND]


def questions(comparison: Comparison, /) -> tuple[Session, ...]:
    """Lists every question a judge answers before the sides are named: the substance of each side, each trial, the ratings of each condition and one of those again."""

    def trial(pair: Pair, /) -> Session:
        """Asks about one pair, in words that follow from the reference alone, so that they are the same whether it shows two sides, two real pictures or a spoiled one."""
        both = {f"{position}.webp": comparison.pictures[file].fitted for position, file in zip(Position, (pair.left, pair.right), strict=True)}
        caption = max(both.values(), key=lambda frame: frame.side).description
        return Session(
            form=Preference,
            question="Left and right show the same subject under the same conditions. Say in one sentence each what shows on the left and on the right. "
            "Then name the side you would rather have for its quality and coherence, or null if you want neither more. "
            f"Last, say which side is a photograph or recording of a real thing, and when you could tell: {', '.join(Discrimination)}. Both can be real and both can be made. "
            f"Write null and '{Discrimination.NOT_AT_ALL}' when you cannot tell.\n\nBoth show {caption}.",
            pictures=both,
            about=pair.file,
            candidate=pair.made or Position.LEFT,
            spoiled=f"{pair.made}.webp" if pair.role is Role.DEGRADED else "",
            captions=(caption,),
        )

    def conditions() -> Iterator[tuple[tuple[tuple[Frame, ...], ...], frozenset[Attribute]]]:
        """Gathers a whole with its crops, several places or maps of one view, or moments of one clip, adjacent ones for what changes from one to the next."""
        every = frozenset(Attribute)
        for pairs in grouped(((pair[0].view, pair[0].view and pair[0].light, pair[0].setting), pair) for pair in comparison.views if not pair[0].is_clip).values():
            held = grouped((pair[0].source_key, pair) for pair in pairs).values()
            yield from ((tuple(sorted(group, key=lambda pair: pair[0].crop))[:CLIP_RUN], every) for group in held if len(group) > 1)
            yield from ((group, every) for group in batched((pair for pair, *others in held if not others), CLIP_RUN))
        for pairs in grouped((pair[0].track_key, pair) for pair in comparison.views if pair[0].is_clip).values():
            ordered = sorted(pairs, key=lambda pair: pair[-1].time)
            first, moments = ordered[0][0], numpy.linspace(ordered[0][-1].time, ordered[-1][-1].time, CLIP_RUN)
            yield tuple(dict.fromkeys(min(ordered, key=lambda pair: abs(pair[-1].time - at)) for at in moments)), every
            starts = dict.fromkeys(round(float(at)) for at in numpy.linspace(0, len(ordered) - CLIP_RUN, CLIP_RUNS) if len(ordered) > CLIP_RUN)
            spots = comparison.draw(f"crops of {first.match_label}").integers(first.size, size=(CLIP_RUNS, 2)).tolist()
            for start, (x, y) in zip(starts, spots, strict=False):
                adjacent = tuple(tuple(frame.crop_around(x, y) for frame in pair) for pair in ordered[start : start + CLIP_RUN])
                yield adjacent, frozenset((Attribute.VARIETY, Attribute.DETAIL, Attribute.MOTION))

    named = (
        "Say in one or two sentences what you see in this picture. Then name the physical substance with the most specific ordinary noun you can support, or write 'uncertain'. "
        "Last, give the center of the one place you would look at closer, in pixels from the top left."
    )
    stills = (pair for pair in comparison.views if comparison.medium is Medium.MATERIAL and pair[0].is_whole_still)
    neutral = min(stills, key=lambda pair: pair[0].view not in {None, View.ARM} or pair[0].light not in {"", Light.OVERCAST}, default=())
    held = tuple(conditions())
    shown = tuple(_rated(comparison, *condition) for condition in held)
    twice = sorted(zip(shown, held, strict=True), key=lambda row: comparison.draw(f"again {row[0].about}").random())[:1]
    return (
        *(Session(form=Recognition, question=named, pictures={"picture.webp": frame.fitted}) for frame in mixed(comparison.draw("recognition"), neutral)),
        *map(trial, comparison.pairs),
        *shown,
        *(_rated(comparison, *condition, again=True) for _, condition in twice),
    )


def closer(comparison: Comparison, seen: Iterable[tuple[Session, Recognition]], /) -> tuple[Session, ...]:
    """Shows at full size, on both sides, the places a judge picked in wholes it saw reduced."""
    chosen = (
        (pair, *own.map_pixel_to(comparison.pictures[own.file], held.x, held.y))
        for session, held in seen
        for own in session.pictures.values()
        for pair in comparison.views
        if max(pair[0].size) > WHOLE_SIZE and any(own.file == frame.file for frame in pair)
    )
    places = tuple(tuple(frame.crop_around(x, y) for frame in pair) for pair, x, y in chosen)
    return (_rated(comparison, places, lead="closer "),) if places else ()


def _rated(comparison: Comparison, pairs: tuple[tuple[Frame, ...], ...], among: frozenset[Attribute] = frozenset(Attribute), /, *, lead: str = "", again: bool = False) -> Session:
    """Asks for ratings of both sides of matched pictures, or of the only one, in what they show `among` some attributes, and in what the loss of a calibration takes from them. The candidate stands on a side drawn by what the question is about, and on the other where it comes `again`."""
    about, positions = f"{lead}{' '.join(pair[0].match_label for pair in pairs)}", tuple(Position)[: len(pairs[0])]
    lost = frozenset[Attribute]() if comparison.anchor is None else comparison.anchor.attributes
    shown = among & lost.union(*(pair[0].attributes for pair in pairs))
    attributes = tuple(item for item in Attribute if item in shown)
    candidate = positions[(int(comparison.draw(about).integers(len(positions))) + again) % len(positions)]
    captions = _numbered(comparison, (pair[0].fitted for pair in pairs))
    sides = "Left and right are two sources of one subject." if len(positions) > 1 else f"There is one source. Use {candidate} for every rating."
    return Session(
        form=Assessment,
        question="\n\n".join((f"{sides} {_ASSESS}", "\n".join(("The numbers show:", *captions)), comparison.medium.context(attributes), rubric_tables(attributes))),
        pictures={f"{position}-{nth}.webp": pair[position is not candidate].fitted for nth, pair in enumerate(pairs, 1) for position in positions},
        about=about,
        candidate=candidate,
        asked=tuple(product(positions, attributes)),
        again=again,
        captions=captions,
    )


@cache
def rubric(medium: Medium, /) -> str:
    """Identifies every word all assessments of a medium share, so that a judge's scale settled on other words stops counting."""
    return content_hash(Session, _ASSESS, medium.context(), rubric_tables()).hex()


# --- [REVEALED]


def diagnosis(comparison: Comparison, marked: tuple[Difference, ...], /) -> tuple[Session, ...]:
    """Shows a judge the most severe of its own marks at full size beside the reference, and nothing to one that marked nothing."""
    opposite = grouped((own.file, other) for own, other in comparison.matching.pairs)
    shown = tuple((nth, held, comparison.pictures[held.defect.picture], max(CROP_SIZE, round(1.5 * held.defect.across))) for nth, held in enumerate(marked[:CLIP_RUN], 1))
    pictures = {f"{side}-{nth}.webp": frame.crop_around(held.defect.x, held.defect.y, size) for nth, held, own, size in shown for side, frame in zip(Side, (own, *opposite.get(own.file, ())), strict=False)}
    names = tuple(f"{Side.CANDIDATE}-{nth}.webp" for nth, *_ in shown)
    marks = tuple(copy.replace(held, defect=held.defect.moved(own, pictures[name], name)) for name, (_, held, own, _) in zip(names, shown, strict=True))
    lines = (
        f"{nth}  {held.attribute.label}, {held.defect.severity}, {held.defect.across} wide at x {held.defect.x} y {held.defect.y} in {held.defect.picture}: {held.defect.loss}"
        for nth, held in enumerate(marks, 1)
    )
    attributes, captions = tuple(dict.fromkeys(held.attribute for held in marks)), _numbered(comparison, (pictures[name] for name in names))
    lead = (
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
    question = (
        lead,
        *(() if opposite else ("No reference is present. Say so where it limits a difference.",)),
        f"The subject is {comparison.subject}.",
        "\n".join(("The marks:", *lines)),
        "\n".join(("The numbers show:", *captions)),
        comparison.medium.context(attributes),
        rubric_tables(attributes),
    )
    return (Session(form=Diagnosis, question="\n\n".join(question), pictures=pictures, marks=marks, captions=captions),) if marks else ()


# --- [FORMS]


@cache
def schema(form: type[Answer], /) -> Mapping[str, object]:
    """The form of an answer in JSON Schema, without the notes this product keeps on its own types."""

    def plain(node: object, /) -> object:
        match node:
            case dict():
                return {key: plain(value) for key, value in node.items() if key not in {"title", "description"}}
            case list():
                return list(map(plain, node))
            case _:
                return node

    _, held = msgspec.json.schema_components((form,), ref_template="#/$defs/{name}")
    parts = {name: plain(part) for name, part in held.items()}
    return {**msgspec.convert(parts.pop(form.__name__), dict[str, object]), **({"$defs": parts} if parts else {})}


# --- [PICTURES]


def drawn(comparison: Comparison, sessions: Iterable[Session], /) -> Outcome[tuple[Path, ...]]:
    """Writes the pictures of some questions the study does not hold yet, each source read once. A spoiled one keeps 8 levels and every sixth pixel, a loss any judge who looks can see."""
    lacking = {path: (session.pictures[name], name == session.spoiled) for session in sessions for name, path in session.files(Path(comparison.home)).items() if not path.is_file()}
    rows = tuple(lacking.items())

    def kept(at: int, codes: ImageCodes, /) -> Outcome[Path]:
        path, (_, spoiled) = rows[at]
        down, across = (numpy.arange(count) // 6 * 6 for count in codes.shape[:2])
        return write_codes(path, codes[down][:, across] // 32 * 32 + 16 if spoiled else codes)

    return visit_frames(((frame, comparison.source(frame)) for _, (frame, _) in rows), kept)


def _numbered(comparison: Comparison, frames: Iterable[Frame], /) -> tuple[str, ...]:
    """Says what each number shows without naming a side or a producer."""

    def line(nth: int, frame: Frame, /) -> str:
        whole = comparison.pictures.get(copy.replace(frame, crop=0).file, comparison.pictures[frame.file])
        times = frame.reduction / whole.reduction
        return f"{nth}  {frame.description}{f', reduced {times:.2g} times' if times > 1.001 else ''}"

    return tuple(starmap(line, enumerate(frames, 1)))
