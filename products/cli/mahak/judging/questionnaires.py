"""Questions answered by hand: a folder for each with its pictures, and a page that shows them one after another in any browser."""

from collections.abc import Mapping
from datetime import datetime
from pathlib import Path
from typing import Annotated, Final, Self

from expression import Ok, Option, option
import msgspec

from rasm.mahak.rubric.attributes import Attribute, SCALE, STEPS
from rasm.records.faults import completed, Outcome
from rasm.records.files import atomic_write, copy_files, read_bytes, RecordFile, remove_folder
from rasm.records.hashes import content_hash

# --- [VALUES] ---------------------------------------------------------------------------

PAGE: Final = Path(__file__).with_name("questions.html")
_ANSWER: Final = "answer.json"
_LEAD: Final = (
    "Look at the pictures of this folder, then write your answer to answer.json beside them in the form schema.json gives. "
    "Answer from these pictures alone. A person can open questions.html one folder up in a browser instead, which asks every question in turn."
)

# --- [TYPES] ----------------------------------------------------------------------------


class Question(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One question as the page asks it: its matter, its words, its pictures with their columns and rows, what each row of them shows, the answer as far as it is settled and what was wrong with the last one given."""

    matter: int
    text: str
    pictures: Mapping[str, tuple[int, int]]
    captions: tuple[str, ...] = ()
    started: Mapping[str, object] = {}
    refused: str = ""


class Sheet(msgspec.Struct, frozen=True, kw_only=True):
    """A question ready to leave with a judge: as the page asks it, the form of its answer and the files of its pictures."""

    question: Question
    schema: Mapping[str, object]
    files: Mapping[str, Path]


class Saved(msgspec.Struct, frozen=True):
    """What a page saves at a moment: every finished answer by the folder of its question."""

    saved: Annotated[datetime, msgspec.Meta(tz=True)]
    answers: Mapping[str, msgspec.Raw]


class Questionnaire(msgspec.Struct, frozen=True, kw_only=True):
    """All that one judge who answers by hand is given in one run, across every comparison. The folder names no subject, no side and no other judge."""

    folder: Path
    questions: dict[str, Question]

    @classmethod
    def of(cls, folder: Path, /) -> Self:
        """Begins the questions of a run."""
        return cls(folder=folder, questions={})

    def given(self, name: str, /) -> Outcome[Option[tuple[Path, msgspec.Raw]]]:
        """Finds the answer to the question of a folder with the file that holds it: the one written beside it, or the latest a page saved."""
        beside = RecordFile(path=self.folder / name / _ANSWER, decoder=msgspec.json.Decoder(msgspec.Raw))

        def latest(held: tuple[tuple[Path, Saved], ...], /) -> Option[tuple[Path, msgspec.Raw]]:
            rows = ((page.saved, path, answer) for path, page in held if (answer := page.answers.get(name)) is not None)
            return option.of_optional(max(rows, key=lambda row: row[0], default=None)).map(lambda row: (row[1].with_name(f"{row[1].name}#{name}"), row[2]))

        def saved() -> Outcome[Option[tuple[Path, msgspec.Raw]]]:
            pages = (RecordFile(path=path, decoder=msgspec.json.Decoder(Saved)).read().map(lambda page, path=path: (path, page)) for path in sorted(self.folder.glob("answers*.json")))
            return completed(pages).map(latest)

        return beside.found().bind(lambda held: saved() if held.is_none() else Ok(held.map(lambda answer: (beside.path, answer))))

    def left(self, sheets: Mapping[str, Sheet], /) -> Outcome[None]:
        """Leaves every question of one comparison that still waits, by the name of its folder, and takes away those of earlier runs nobody answered."""

        def placed(room: Path, sheet: Sheet, /) -> Outcome[Path]:
            form = msgspec.json.format(msgspec.json.encode(sheet.schema))
            copies = copy_files((path, room / shown) for shown, path in sheet.files.items())
            return copies.bind(lambda _: atomic_write(room / "schema.json", form)).bind(lambda _: atomic_write(room / "question.txt", f"{_LEAD}\n\n{sheet.question.text}\n".encode()))

        self.questions.update({name: sheet.question for name, sheet in sheets.items()})
        stale = tuple(room for room in self.folder.glob("[0-9]-*") if room.name not in self.questions and not (room / _ANSWER).exists())
        written = completed(placed(room, sheet) for name, sheet in sheets.items() for room in (self.folder / name,) if not (room / "question.txt").is_file())
        return written.bind(lambda _: completed(map(remove_folder, stale))).bind(lambda _: self._bound()).map(lambda _: None)

    def _bound(self) -> Outcome[Path]:
        """Writes the page over every question of this run. A browser keeps drafts by the name of the study as it is hashed here, so another study of the same pictures starts empty."""
        held = {
            "study": content_hash(Questionnaire, self.folder.parent.parent.name, self.folder.name).hex()[:12],
            "questions": dict(sorted(self.questions.items())),
            "attributes": {attribute.value: (attribute.label, attribute.question) for attribute in Attribute},
            "grades": tuple((step, SCALE.get(step, "")) for step in reversed(STEPS)),
        }
        data = msgspec.json.encode(held).replace(b"<", b"\\u003c")
        return read_bytes(PAGE).bind(lambda page: atomic_write(self.folder / PAGE.name, page.replace(b"{{study}}", data)))
