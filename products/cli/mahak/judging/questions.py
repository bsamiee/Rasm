"""Evaluation sessions: blind questions, revealed diagnosis, answer schemas, and image export."""

from bisect import bisect
from collections import Counter
from collections.abc import Iterable, Iterator, Mapping
import copy
from functools import cache, cached_property
from itertools import batched, product, starmap
import math
from pathlib import Path
from typing import Annotated, Final, Self

import msgspec
import numpy

from rasm.mahak.comparisons import Comparison, Pair, Position, Role, shuffled
from rasm.mahak.rubric.attributes import Attribute, Discrimination, GRADE_STEPS, rubric_tables, Severity
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import ImageCodes
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import CLIP_RUN, CLIP_RUNS
from rasm.mahak.views.shots import CROP_SIZE, View, WHOLE_SIZE
from rasm.rasters.files.images import write_codes
from rasm.records.faults import Outcome
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_ASSESSMENT_PROMPT: Final = (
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
    """Visible defect located by center `(x, y)` and diameter `across` in picture pixels."""

    picture: str
    x: int
    y: int
    across: int
    severity: Severity
    loss: str

    def in_frame(self, own: Frame, other: Frame, name: str, /) -> "Defect":
        """Maps this defect from `own` into another crop `other` of the same source under `name`."""
        x, y = own.map_pixel_to(other, self.x, self.y)
        across = round(self.across * own.reduction / other.reduction)
        return copy.replace(self, picture=name, x=x, y=y, across=min(max(1, across), max(other.size)))

    def overlaps(self, other: Self, pictures: Mapping[str, Frame], /) -> bool:
        """Whether two defects intersect in source pixel space."""
        own, beside = pictures[self.picture], pictures[other.picture]
        apart = math.dist(own.source_pixel(self.x, self.y), beside.source_pixel(other.x, other.y))
        reach = self.across * own.reduction + other.across * beside.reduction
        return (own.source, own.index) == (beside.source, beside.index) and apart <= reach / 2.0


class Recognition(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Unprompted substance identification and point of interest for closer inspection."""

    observation: str
    substance: str
    x: int
    y: int


class Preference(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Side-by-side descriptions, quality preference, and authenticity discrimination (`None` for neither)."""

    left: str
    right: str
    wanted: Position | None
    real: Position | None
    told: Discrimination


class Rating(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Single attribute rating for one side, with `grade` set to `None` when unobservable."""

    position: Position
    attribute: Attribute
    picture: str
    observation: str
    defects: tuple[Defect, ...]
    grade: Annotated[float, msgspec.Meta(ge=1.0, le=10.0)] | None

    @property
    def score(self) -> float | None:
        """Rubric step at or below both `grade` and the ceiling imposed by marked defects."""
        found = Counter(defect.severity for defect in self.defects)
        leaves = (severity.leaves[min(count, len(severity.leaves)) - 1] for severity, count in found.items())
        return None if self.grade is None else GRADE_STEPS[max(bisect(GRADE_STEPS, min((self.grade, *leaves)) + 1e-9) - 1, 0)]


class Assessment(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Per-side attribute ratings for one matched viewing condition."""

    ratings: tuple[Rating, ...]


class Difference(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Confirmed candidate defect beside the reference, with candidate cause, alternative, and discriminating test."""

    attribute: Attribute
    defect: Defect
    candidate: str
    reference: str
    cause: str
    alternative: str
    test: str


class Diagnosis(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Post-reveal confirmed differences and candidate strengths to preserve."""

    differences: tuple[Difference, ...]
    strengths: tuple[str, ...]


# --- [SESSIONS]


class Session(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Self-contained judge prompt with pictures, expected answer `form`, and hidden evaluation metadata."""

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

    @cached_property
    def _filenames(self) -> Mapping[str, str]:
        """A degraded control and its original need distinct files."""
        return {name: f"{content_hash(Frame, frame.identity, name == self.spoiled).hex()}.webp" for name, frame in self.pictures.items()}

    @cached_property
    def sides(self) -> Mapping[Position | None, Side]:
        """Only the assessment knows which side the judge saw at each position."""
        return {position: Side.CANDIDATE if position is self.candidate else Side.REFERENCE for position in Position}

    def identity(self, *asked: object) -> str:
        """Content hash over prompt, schema, frame identities, flags, and `asked` judge identity."""
        return content_hash(Session, *asked, self.question, answer_schema(self.form), {name: frame.identity for name, frame in self.pictures.items()}, self.spoiled, self.again).hex()

    def files(self, study: Path, /) -> Mapping[str, Path]:
        """Paths of this session's pictures in a study."""
        folder = study / "pictures"
        return {name: folder / file for name, file in self._filenames.items()}

    def map_defect(self, defect: Defect, comparison: Comparison, /) -> Defect:
        """Translates a session-local `defect` back into the corresponding comparison frame."""
        own = self.pictures[defect.picture]
        return defect.in_frame(own, comparison.pictures[own.file], own.file)

    def contradictions(self, answer: Answer, /) -> Iterator[tuple[bool, str]]:
        """Each message names the offending JSON path in the original answer."""
        sizes = {(name, frame.side): frame.size for name, frame in self.pictures.items()}

        def misplaced(defect: Defect, side: Side, /) -> bool:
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
                    yield from ((misplaced(defect, side), f"$.ratings[{at}].defects[{nth}] names no loss inside a picture of the {rating.position}") for nth, defect in enumerate(rating.defects))
            case Diagnosis(differences=differences):
                yield from ((misplaced(held.defect, Side.CANDIDATE), f"$.differences[{at}].defect names no loss inside a picture of the {Side.CANDIDATE}") for at, held in enumerate(differences))


# --- [OPERATIONS] -----------------------------------------------------------------------


def active_messages(rows: Iterable[tuple[object, str]], /) -> tuple[str, ...]:
    """Messages keep their order and may repeat for distinct pictures."""
    return tuple(message for applies, message in rows if applies)


def _frame_captions(comparison: Comparison, frames: Iterable[Frame], /) -> tuple[str, ...]:
    def format_line(nth: int, frame: Frame, /) -> str:
        whole = comparison.pictures.get(copy.replace(frame, crop=0).file) or comparison.pictures[frame.file]
        times = frame.reduction / whole.reduction
        return f"{nth}  {frame.description}{f', reduced {times:.2g} times' if times > 1.001 else ''}"

    return tuple(starmap(format_line, enumerate(frames, 1)))


# --- [BLIND]


def questions(comparison: Comparison, /) -> tuple[Session, ...]:
    """Builds all blind sessions for `comparison`: recognition, pair trials, condition assessments, and one repeat."""

    def trial(pair: Pair, /) -> Session:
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
            spots = comparison.rng(f"crops of {first.match_label}").integers(first.size, size=(CLIP_RUNS, 2)).tolist()
            for start, (x, y) in zip(starts, spots, strict=False):
                adjacent = tuple(tuple(frame.crop_around(x, y) for frame in pair) for pair in ordered[start : start + CLIP_RUN])
                yield adjacent, frozenset((Attribute.VARIETY, Attribute.DETAIL, Attribute.MOTION))

    recognition_prompt = (
        "Say in one or two sentences what you see in this picture. Then name the physical substance with the most specific ordinary noun you can support, or write 'uncertain'. "
        "Last, give the center of the one place you would look at closer, in pixels from the top left."
    )
    stills = (pair for pair in comparison.views if comparison.medium is Medium.MATERIAL and pair[0].is_whole_still)
    neutral = min(stills, key=lambda pair: pair[0].view not in {None, View.ARM} or pair[0].light not in {"", Light.OVERCAST}, default=())
    held = tuple(conditions())
    shown = tuple(_assessment_session(comparison, *condition) for condition in held)
    twice = sorted(zip(shown, held, strict=True), key=lambda row: comparison.rng(f"again {row[0].about}").random())[:1]
    return (
        *(Session(form=Recognition, question=recognition_prompt, pictures={"picture.webp": frame.fitted}) for frame in shuffled(comparison.rng("recognition"), neutral)),
        *map(trial, comparison.pairs),
        *shown,
        *(_assessment_session(comparison, *condition, again=True) for _, condition in twice),
    )


def closeup_sessions(comparison: Comparison, seen: Iterable[tuple[Session, Recognition]], /) -> tuple[Session, ...]:
    """Builds full-resolution assessment crops around points picked during recognition on reduced stills."""
    chosen = (
        (pair, *own.map_pixel_to(comparison.pictures[own.file], held.x, held.y))
        for session, held in seen
        for own in session.pictures.values()
        for pair in comparison.views
        if max(pair[0].size) > WHOLE_SIZE and any(own.file == frame.file for frame in pair)
    )
    places = tuple(tuple(frame.crop_around(x, y) for frame in pair) for pair, x, y in chosen)
    return (_assessment_session(comparison, places, lead="closer "),) if places else ()


def _assessment_session(comparison: Comparison, pairs: tuple[tuple[Frame, ...], ...], among: frozenset[Attribute] = frozenset(Attribute), /, *, lead: str = "", again: bool = False) -> Session:
    about, positions = f"{lead}{' '.join(pair[0].match_label for pair in pairs)}", tuple(Position)[: len(pairs[0])]
    lost = frozenset[Attribute]() if comparison.anchor is None else comparison.anchor.attributes
    shown = among & lost.union(*(pair[0].attributes for pair in pairs))
    attributes = tuple(item for item in Attribute if item in shown)
    candidate = positions[(int(comparison.rng(about).integers(len(positions))) + again) % len(positions)]
    fitted = tuple(tuple(frame.fitted for frame in pair) for pair in pairs)
    captions = _frame_captions(comparison, (pair[0] for pair in fitted))
    sides = "Left and right are two sources of one subject." if len(positions) > 1 else f"There is one source. Use {candidate} for every rating."
    return Session(
        form=Assessment,
        question="\n\n".join((f"{sides} {_ASSESSMENT_PROMPT}", "\n".join(("The numbers show:", *captions)), comparison.medium.context(attributes), rubric_tables(attributes))),
        pictures={f"{position}-{nth}.webp": pair[position is not candidate] for nth, pair in enumerate(fitted, 1) for position in positions},
        about=about,
        candidate=candidate,
        asked=tuple(product(positions, attributes)),
        again=again,
        captions=captions,
    )


@cache
def rubric_digest(medium: Medium, /) -> str:
    """Digest over the shared assessment wording and rubric tables of `medium`."""
    return content_hash(Session, _ASSESSMENT_PROMPT, medium.context(), rubric_tables()).hex()


# --- [REVEALED]


def diagnosis_sessions(comparison: Comparison, marked: tuple[Difference, ...], /) -> tuple[Session, ...]:
    """Builds a post-reveal diagnosis session showing top blind defects at full size beside the reference."""
    if not marked:
        return ()
    shown = tuple((nth, held, comparison.pictures[held.defect.picture], max(CROP_SIZE, round(1.5 * held.defect.across))) for nth, held in enumerate(marked[:CLIP_RUN], 1))
    pictures = {
        f"{side}-{nth}.webp": frame.crop_around(held.defect.x, held.defect.y, size)
        for nth, held, own, size in shown
        for side, frame in zip(Side, (own, *comparison.references.get(own.file, ())), strict=False)
    }
    names = tuple(f"{Side.CANDIDATE}-{nth}.webp" for nth, *_ in shown)
    marks = tuple(copy.replace(held, defect=held.defect.in_frame(own, pictures[name], name)) for name, (_, held, own, _) in zip(names, shown, strict=True))
    lines = (
        f"{nth}  {held.attribute.label}, {held.defect.severity}, {held.defect.across} wide at x {held.defect.x} y {held.defect.y} in {held.defect.picture}: {held.defect.loss}"
        for nth, held in enumerate(marks, 1)
    )
    attributes, captions = tuple(dict.fromkeys(held.attribute for held in marks)), _frame_captions(comparison, (pictures[name] for name in names))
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
        *(() if comparison.references else ("No reference is present. Say so where it limits a difference.",)),
        f"The subject is {comparison.subject}.",
        "\n".join(("The marks:", *lines)),
        "\n".join(("The numbers show:", *captions)),
        comparison.medium.context(attributes),
        rubric_tables(attributes),
    )
    return (Session(form=Diagnosis, question="\n\n".join(question), pictures=pictures, marks=marks, captions=captions),)


# --- [SCHEMAS]


@cache
def answer_schema(form: type[Answer], /) -> Mapping[str, object]:
    """JSON Schema for `form` with docstring-derived `title` and `description` entries stripped."""

    def strip_notes(node: object, /) -> object:
        match node:
            case dict():
                return {key: strip_notes(value) for key, value in node.items() if key not in {"title", "description"}}
            case list():
                return list(map(strip_notes, node))
            case _:
                return node

    _, held = msgspec.json.schema_components((form,), ref_template="#/$defs/{name}")
    parts = {name: strip_notes(part) for name, part in held.items()}
    return {**msgspec.convert(parts.pop(form.__name__), dict[str, object]), **({"$defs": parts} if parts else {})}


# --- [PICTURES]


def write_session_images(comparison: Comparison, sessions: Iterable[Session], /) -> Outcome[tuple[Path, ...]]:
    """Writes missing session images under the study folder, degrading spoiled controls to 6x6 blocks and 8 levels."""
    lacking = {path: (session.pictures[name], name == session.spoiled) for session in sessions for name, path in session.files(Path(comparison.home)).items() if not path.is_file()}
    rows = tuple(lacking.items())

    def save_image(at: int, codes: ImageCodes, /) -> Outcome[Path]:
        path, (_, spoiled) = rows[at]
        if spoiled:
            down, across = (numpy.arange(count) // 6 * 6 for count in codes.shape[:2])
            return write_codes(path, codes[down][:, across] // 32 * 32 + 16)
        return write_codes(path, codes)

    return comparison.visit_frames((frame for _, (frame, _) in rows), save_image)
