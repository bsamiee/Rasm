"""Materials found by the words people use for them, by a picture or by colors, those of a library beside a person's own."""

from collections.abc import Iterable, Mapping
import ctypes
from enum import auto, StrEnum
from functools import cached_property, partial
import math
from pathlib import Path
from typing import Self

from expression import Error, Ok
import msgspec

from rasm.bindings.library import Handle
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.textures.materials.appearances import Appearance, Comparison, Difference
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Preset, SHIPPED, Stage

# --- [TYPES] ----------------------------------------------------------------------------


class Look(msgspec.Struct, frozen=True, eq=False):
    """What a material shows once it is formed.

    - `appearance`: What a search compares, with its colors
    - `picture`: Image of one repeat, or of a part of a material that never repeats
    - `extent`: Meters it spans across and down
    """

    appearance: Appearance
    picture: Path
    extent: tuple[float, float]


class SearchEntry(msgspec.Struct, frozen=True, eq=False):
    """A material of one's own to find beside those of a library.

    - `terms`: Other words it is found by, as its tags, a note or the name of its folder
    - `design`: What forms it, `None` for a material that has a name alone
    - `look`: What it shows, `None` for a material found by words alone
    """

    name: str
    terms: tuple[str, ...] = ()
    design: Design | None = None
    look: Look | None = None


class AnswerKind(StrEnum):
    """Text of a match that answered a word."""

    NONE = auto()
    NAME = auto()
    LOOK = auto()
    LAYER = auto()
    CONTROL = auto()
    SOURCE = auto()
    MEANING = auto()


class Answer(msgspec.Struct, frozen=True, kw_only=True):
    """What answered one word of a search.

    - `text`: The answer as a person reads it, empty where nothing answered
    - `place`: Where it stands in the design of the match, as an edit takes it, empty for the match as a whole
    - `closeness`: 1 for the word itself, less for a longer word, another ending or a slip of the keyboard
    - `worth`: That closeness, less for a longer text and by kind from a name down to a sentence
    - `weight`: How far the word narrows the materials, 0 for one that only joins others
    """

    word: str
    kind: AnswerKind
    text: str
    place: str
    closeness: float
    worth: float
    weight: float


class Match(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A look, a chain or a material of one's own that answers a search.

    - `text`: Its design, with every layer that answers a word, as rain laid on slate. `None` for a material that has a name alone
    - `stage`, `preset`: Stage and look it stands on
    - `chain`: Name in the listing of a whole material or history that comes with the library
    - `look`: What it shows bare, `None` where nobody measured it
    - `difference`: How far that look lies from the one asked for, `None` for a search by words alone or a match without a look
    - `entry`: Material of one's own it is, `None` for those of the library
    - `width`: Meters a picture spans to show it, 0 where nothing states it
    - `score`: 1 where every word names it and it looks as asked for
    """

    library: MaterialLibrary
    title: str
    text: str | None
    stage: Stage | None
    preset: Preset | None
    chain: str | None
    look: Look | None
    entry: SearchEntry | None
    source: str
    width: float
    score: float
    answers: tuple[Answer, ...]
    difference: Difference | None = None

    def design(self) -> Outcome[Design]:
        """Opens the design it stands for, or tells that it has none."""
        if self.text is None:
            return Error(Fault.of(Reason.ABSENT, self.title, member="design"))
        own = None if self.entry is None else self.entry.design
        return Design.read(self.library, self.text) if own is None else Design.read(self.library, self.text, folder=own.folder).map(lambda made: msgspec.structs.replace(made, planes=own.planes))


class MaterialSearch(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """The words and looks of every preset, chain and material of one's own, gathered once for any number of searches from any thread."""

    library: MaterialLibrary
    entries: tuple[SearchEntry, ...]
    looks: Mapping[tuple[str, str], Look]
    handle: Handle

    @classmethod
    def of(cls, library: MaterialLibrary, entries: Iterable[SearchEntry] = (), /, *, looks: Path | None = None) -> Outcome[Self]:
        """Gathers the words of a library, on a machine that can form no material too, and those of one's own materials.

        Args:
            library: Library to search.
            entries: Materials of one's own.
            looks: File of measured looks another build of the library wrote, with its pictures in a folder of the same name beside it. Left out, those installed with this package, which an install from a checkout goes without.

        Returns:
            The search, or a fault for an entry or a file it cannot read.
        """
        own, native, shown = tuple(entries), library.native, SHIPPED.with_name("looks.json") if looks is None else looks

        def stated(entry: SearchEntry, /) -> Outcome[ctypes.Structure]:
            text = {} if entry.design is None else {"text": entry.design.text}
            return native.records.record("material_search_entry", {"name": entry.name, "terms": tuple(term.encode() for term in entry.terms), **text}, entry.name)

        def gathered(rows: tuple[ctypes.Structure, ...], /) -> Outcome[Handle]:
            listed = (native.records.types.structure("material_search_entry") * len(rows))(*rows)
            return native.create("material_search_create", "search", library.native.handle, listed, len(rows))

        handle = accumulated(map(stated, own)).bind(gathered)
        seen = _looks(shown) if looks is not None or shown.is_file() else Ok({})
        return combined(handle, seen).map(lambda held, seen: cls(library=library, entries=own, looks=seen, handle=held))

    def find(self, text: str = "", /, *, like: Appearance | None = None, comparison: Comparison | None = None, least: float = 0.0) -> Outcome[tuple[Match, ...]]:
        """Finds what answers the words of a text by name, look, control, source or meaning, a misspelled word too, and what looks like a picture.

        Args:
            text: Words in any order. Without any, every look and entry in the order of the library.
            like: Picture or colors to look like, which weighs as much as a word that names a single material.
            comparison: What counts in how alike two pictures are, where the usual does not fit.
            least: Share of the best score a match needs to be kept.

        Returns:
            Matches, the best first, or a fault where a look is asked for and nobody measured any.
        """
        found = self._found(text, 0.0 if like is not None else least).map(self._matches)
        if like is None:
            return found
        if not self.looks and all(entry.look is None for entry in self.entries):
            return Error(Fault.of(Reason.ABSENT, "search", "Pass `looks`, the file a release build of the library writes", member="measured looks"))
        return found.bind(lambda matches: self._alike(matches, like, Comparison() if comparison is None else comparison, least))

    def _found(self, text: str, least: float, /) -> Outcome[Handle]:
        words = text.encode()
        return self.library.native.create("material_search_find", text, self.handle, words, len(words), least)

    @cached_property
    def _whole(self) -> float:
        """Weight of a word that names a single material, by how many there are."""
        return self._found("", 0.0).map(lambda handle: math.log1p(self.library.native.read("material_matches_read", handle).count)).default_value(1.0)

    def _alike(self, matches: tuple[Match, ...], like: Appearance, comparison: Comparison, least: float, /) -> Outcome[tuple[Match, ...]]:
        """Ranks matches by their words and by how alike they look together."""
        looks = {index: match.look.appearance for index, match in enumerate(matches) if match.look is not None}
        spoken = math.fsum(row[0].weight for row in zip(*(match.answers for match in matches), strict=True) if any(answer.worth > 0.0 for answer in row))

        def ranked(differences: tuple[Difference, ...], /) -> tuple[Match, ...]:
            apart = dict(zip(looks, differences, strict=True))
            alike = {index: self._whole * math.exp(-found.distance) for index, found in apart.items()}
            scored = (msgspec.structs.replace(match, score=(match.score * spoken + alike.get(index, 0.0)) / (spoken + self._whole), difference=apart.get(index)) for index, match in enumerate(matches))
            held = sorted(scored, key=lambda match: match.score, reverse=True)
            return tuple(match for match in held if match.score >= least * held[0].score)

        return comparison.differences(self.library, like, looks.values()).map(ranked)

    def _matches(self, handle: Handle, /) -> tuple[Match, ...]:
        native, stages = self.library.native, self.library.listing.stages
        found = native.read("material_matches_read", handle)
        words = tuple((word.text.decode(), word.weight) for word in found.words[: found.word_count])
        kinds = {code: AnswerKind(case) for case, code in native.records.listing.interface.cases["material_answer_kind"].items()}
        return tuple(map(partial(_match, self, stages, kinds, words), found.matches[: found.count]))


# --- [LOOKS]


class _Seen(msgspec.Struct, frozen=True):
    appearance: Appearance
    picture: str
    extent: tuple[float, float]


class _Looks(msgspec.Struct, frozen=True):
    stages: Mapping[str, Mapping[str, _Seen]]
    chains: Mapping[str, _Seen]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _looks(path: Path, /) -> Outcome[Mapping[tuple[str, str], Look]]:
    """Reads the looks of presets by stage and name, and those of chains by name alone."""

    def look(seen: _Seen, /) -> Look:
        return Look(seen.appearance, path.with_suffix("") / seen.picture, seen.extent)

    def named(held: _Looks, /) -> Mapping[tuple[str, str], Look]:
        presets = {(stage, name): look(seen) for stage, group in held.stages.items() for name, seen in group.items()}
        return presets | {(name, ""): look(seen) for name, seen in held.chains.items()}

    return RecordFile(path=path, decoder=msgspec.json.Decoder(_Looks)).read().map(named)


def _match(search: MaterialSearch, stages: Mapping[str, Stage], kinds: Mapping[int, AnswerKind], words: tuple[tuple[str, float], ...], held: ctypes.Structure, /) -> Match:
    def read(text: bytes | None, /) -> str:
        return "" if text is None else text.decode()

    def answer(word: tuple[str, float], row: ctypes.Structure, /) -> Answer:
        return Answer(word=word[0], kind=kinds[row.kind], text=read(row.text), place=read(row.place), closeness=row.closeness, worth=row.worth, weight=word[1])

    record, preset = read(held.record), read(held.preset)
    stage, entry = stages.get(record), search.entries[held.entry - 1] if held.entry else None
    return Match(
        library=search.library,
        title=read(held.title),
        text=None if held.text is None else read(held.text),
        stage=stage,
        preset=None if stage is None else stage.bases.get(preset),
        chain=record if record and stage is None else None,
        look=search.looks.get((record, preset)) if entry is None else entry.look,
        entry=entry,
        source=read(held.source),
        width=held.width,
        score=held.score,
        answers=tuple(map(answer, words, held.answers[: len(words)] if held.answers else ())),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AnswerKind", "Look", "Match", "MaterialSearch", "SearchEntry"]
