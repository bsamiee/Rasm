"""Materials found by the words people use for them or by what they look like, those of a library beside a person's own."""

from collections.abc import Iterable, Mapping
import ctypes
from enum import auto, StrEnum
from functools import partial
from pathlib import Path
from typing import Self

from expression import Error, Ok
import msgspec
import numpy

from rasm.bindings.library import Handle
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, xyz_to_oklab
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Preset, Stage

# --- [TYPES] ----------------------------------------------------------------------------


class SearchEntry(msgspec.Struct, frozen=True, eq=False):
    """A material of one's own to find beside those of a library.

    - `terms`: Other words it is found by, as its tags, a note or the name of its folder
    - `design`: What forms it, `None` for a material that has a name alone
    """

    name: str
    terms: tuple[str, ...] = ()
    design: Design | None = None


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
    """

    word: str
    kind: AnswerKind
    text: str
    place: str
    closeness: float
    worth: float


class Look(msgspec.Struct, frozen=True, eq=False):
    """What a material shows once it is formed, as the build of the library measured it.

    - `colors`: Lightness, green to red and blue to yellow in Oklab, then the share of the picture near that color, by falling share
    - `picture`: Image of one repeat, or of a part of a material that never repeats
    - `extent`: Meters it spans across and down
    """

    colors: tuple[tuple[float, float, float, float], ...]
    picture: Path
    extent: tuple[float, float]

    def apart(self, color: tuple[float, float, float], /) -> float:
        """Measures how far its colors lie from one in linear Rec.709, each by its share. A person tells two colors apart from about 0.02."""
        held, sought = numpy.array(self.colors, numpy.float64), xyz_to_oklab(numpy.array(color, numpy.float64) @ BT709_RGB_TO_XYZ.T)
        return float(numpy.average(numpy.linalg.norm(held[:, :3] - sought, axis=1), weights=held[:, 3]))


class Match(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A look, a chain or a material of one's own that answers a search.

    - `text`: Its design, with every layer that answers a word, as rain laid on slate. `None` for a material that has a name alone
    - `stage`, `preset`: Stage and look it stands on
    - `chain`: Name in the listing of a whole material or history that comes with the library
    - `look`: What it shows bare, `None` where the search was given no measured looks or they leave it out
    - `entry`: Material of one's own it is, `None` for those of the library
    - `width`: Meters a picture spans to show it, 0 where nothing states it
    - `score`: 1 where every word names it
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

    def design(self) -> Outcome[Design]:
        """Opens the design it stands for, or tells that it has none."""
        if self.text is None:
            return Error(Fault.of(Reason.ABSENT, self.title, member="design"))
        own = None if self.entry is None else self.entry.design
        return Design.read(self.library, self.text) if own is None else Design.read(self.library, self.text, folder=own.folder).map(lambda made: msgspec.structs.replace(made, planes=own.planes))


class MaterialSearch(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """The words of every look, chain and material of one's own, gathered once for any number of searches from any thread."""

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
            looks: File of measured looks a build of the library writes, `rasm-materials-looks.json` with its pictures in a folder of the same name beside it.

        Returns:
            The search, or a fault for an entry or a file it cannot read.
        """
        own, native = tuple(entries), library.native

        def stated(entry: SearchEntry, /) -> Outcome[ctypes.Structure]:
            text = {} if entry.design is None else {"text": entry.design.text}
            return native.records.record("material_search_entry", {"name": entry.name, "terms": tuple(term.encode() for term in entry.terms), **text}, entry.name)

        def gathered(rows: tuple[ctypes.Structure, ...], /) -> Outcome[Handle]:
            listed = (native.records.types.structure("material_search_entry") * len(rows))(*rows)
            return native.create("search_create", "search", library.handle, listed, len(rows))

        handle = accumulated(map(stated, own)).bind(gathered)
        return combined(handle, Ok({}) if looks is None else _looks(looks)).map(lambda held, seen: cls(library=library, entries=own, looks=seen, handle=held))

    def find(self, text: str = "", /, *, least: float = 0.0) -> Outcome[tuple[Match, ...]]:
        """Finds what answers the words of a text by name, look, control, source or meaning, a misspelled word too.

        Args:
            text: Words in any order. Without any, every look and entry in the order of the library.
            least: Share of the best score a match needs to be kept.

        Returns:
            Matches, the best first.
        """
        words = text.encode()
        return self.library.native.create("search_find", text, self.handle, words, len(words), least).map(self._matches)

    def _matches(self, handle: Handle, /) -> tuple[Match, ...]:
        native, stages = self.library.native, self.library.listing.stages
        found = native.read("matches_read", handle)
        words = tuple(word.text.decode() for word in found.words[: found.word_count])
        kinds = {code: AnswerKind(case) for case, code in native.records.listing.interface.cases["material_answer_kind"].items()}
        return tuple(map(partial(_match, self, stages, kinds, words), found.matches[: found.count]))


# --- [LOOKS]


class _Appearance(msgspec.Struct, frozen=True):
    colors: tuple[float, ...]


class _Seen(msgspec.Struct, frozen=True):
    appearance: _Appearance
    picture: str
    extent: tuple[float, float]


class _Looks(msgspec.Struct, frozen=True):
    stages: Mapping[str, Mapping[str, _Seen]]
    chains: Mapping[str, _Seen]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _looks(path: Path, /) -> Outcome[Mapping[tuple[str, str], Look]]:
    """Reads the looks of presets by stage and name, and those of chains by name alone."""

    def look(seen: _Seen, /) -> Look:
        lanes = seen.appearance.colors
        return Look(tuple(zip(lanes[::4], lanes[1::4], lanes[2::4], lanes[3::4], strict=True)), path.with_suffix("") / seen.picture, seen.extent)

    def named(held: _Looks, /) -> Mapping[tuple[str, str], Look]:
        presets = {(stage, name): look(seen) for stage, group in held.stages.items() for name, seen in group.items()}
        return presets | {(name, ""): look(seen) for name, seen in held.chains.items()}

    return RecordFile(path=path, decoder=msgspec.json.Decoder(_Looks)).read().map(named)


def _match(search: MaterialSearch, stages: Mapping[str, Stage], kinds: Mapping[int, AnswerKind], words: tuple[str, ...], held: ctypes.Structure, /) -> Match:
    def read(text: bytes | None, /) -> str:
        return "" if text is None else text.decode()

    def answer(word: str, row: ctypes.Structure, /) -> Answer:
        return Answer(word=word, kind=kinds[row.kind], text=read(row.text), place=read(row.place), closeness=row.closeness, worth=row.worth)

    record, preset = read(held.record), read(held.preset)
    stage = stages.get(record)
    return Match(
        library=search.library,
        title=read(held.title),
        text=None if held.text is None else read(held.text),
        stage=stage,
        preset=None if stage is None else stage.bases.get(preset),
        chain=record if record and stage is None else None,
        look=search.looks.get((record, preset)),
        entry=search.entries[held.entry - 1] if held.entry else None,
        source=read(held.source),
        width=held.width,
        score=held.score,
        answers=tuple(map(answer, words, held.answers[: len(words)] if held.answers else ())),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AnswerKind", "Look", "Match", "MaterialSearch", "SearchEntry"]
