"""Texts a face is measured and checked on, and the letter form, mark, word and pair runs they give."""

from functools import cached_property
lazy from collections.abc import Iterator
lazy from itertools import groupby, product
lazy from unicodedata import category

import msgspec

from rasm.fonts.sources.names import Code, Form

# --- [TYPES] ----------------------------------------------------------------------------


class Corpus(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, dict=True):
    """Texts by what they show of a face. `first | second` joins two corpora, each text once.

    Attributes:
        prose: Unmarked lines by BCP 47 language, which set the word space, the kerning rhythm and the line.
        marked: Fully vocalized lines.
        quranic: Lines with Quranic signs.
        descending: Lines whose descenders carry marks.
        words: Lines of vocalized words.
        digits: Digits with their separators and signs.
        punctuation: Punctuation in context.
        kashidas: Words lengthened by kashidas.
        joins: Words whose joins are composited pixel by pixel.
        zwnj: Words parted by a zero width non-joiner.
        ligatures: Words holding ligatures.
        letters: Letters whose every form is crossed with the marks.
        vowels: Vowel marks and their pairs with a shadda.
        mark_stacks: Taller stacks of marks.
    """

    prose: frozendict[str, tuple[str, ...]] = frozendict()
    marked: tuple[str, ...] = ()
    quranic: tuple[str, ...] = ()
    descending: tuple[str, ...] = ()
    words: tuple[str, ...] = ()
    digits: tuple[str, ...] = ()
    punctuation: tuple[str, ...] = ()
    kashidas: tuple[str, ...] = ()
    joins: tuple[str, ...] = ()
    zwnj: tuple[str, ...] = ()
    ligatures: tuple[str, ...] = ()
    letters: tuple[Code, ...] = ()
    vowels: tuple[str, ...] = ()
    mark_stacks: tuple[str, ...] = ()

    @cached_property
    def languages(self) -> tuple[str | None, ...]:
        """Languages every run is shaped under, `None` for the font's default system."""
        return (*self.prose, None)

    @cached_property
    def plain(self) -> tuple[str, ...]:
        """Unmarked prose lines of every language."""
        return tuple(*lines for lines in self.prose.values())

    @cached_property
    def lines(self) -> tuple[str, ...]:
        """Every text line of every kind, each once in first-seen order."""
        return tuple(
            dict.fromkeys((*self.plain, *self.marked, *self.quranic, *self.descending, *self.words, *self.digits, *self.punctuation, *self.kashidas, *self.joins, *self.zwnj, *self.ligatures))
        )

    @cached_property
    def matrix(self) -> tuple[str, ...]:
        """Every form of every letter under every vowel and mark stack."""
        return tuple(*self.forms(code, marks) for code, marks in product(self.letters, (*self.vowels, *self.mark_stacks)))

    @cached_property
    def word_runs(self) -> tuple[str, ...]:
        """Each word of the marked, Quranic and word lines once, a word of marks alone between its neighbors."""
        return tuple(
            dict.fromkeys(
                " ".join(words[max(index - 1, 0) : index + 2]) if all(category(character) == "Mn" for character in word) else word
                for words in (line.split() for line in (*self.marked, *self.quranic, *self.words))
                for index, word in enumerate(words)
            )
        )

    def __or__(self, other: Corpus, /) -> Corpus:
        """Returns the texts of both corpora, each once, this corpus's first."""
        one, two = map(msgspec.structs.asdict, (self, other))
        prose = {language: tuple(dict.fromkeys((*self.prose.get(language, ()), *other.prose.get(language, ())))) for language in self.prose | other.prose}
        return msgspec.convert({name: tuple(dict.fromkeys((*texts, *two[name]))) for name, texts in one.items()} | {"prose": prose}, Corpus)

    def runs(self, *texts: tuple[str, ...]) -> Iterator[tuple[str, str | None]]:
        """Returns each distinct text under each language and the default system, in first-seen order."""
        return product(dict.fromkeys(*kind for kind in texts), self.languages)

    @staticmethod
    def forms(code: int, /, *marks: str) -> tuple[str, ...]:
        """Returns the isolated, initial, medial, and final run of a letter with marks after it, each joining side held open by U+200D."""
        text = "".join((chr(code), *marks))
        return tuple(form.opened(text) for form in Form)

    def pairs(self, around: str | None = None, marks: tuple[str, ...] = ("",), /) -> tuple[str, ...]:
        """Returns every ordered pair of corpus letters, the first letter and its marks outermost.

        Args:
            around: Letter the pair sits between, `None` for a pair alone.
            marks: Mark sequences typed after each letter of the pair, `("",)` for unmarked pairs.
        """
        context = around or ""
        clusters = (f"{chr(code)}{mark}" for code, mark in product(self.letters, marks))
        return tuple(f"{context}{left}{right}{context}" for left, right in product(clusters, repeat=2))


# --- [OPERATIONS] -----------------------------------------------------------------------


def mark_runs(text: str, /) -> Iterator[tuple[bool, str]]:
    """Returns the runs of letters and of marks a text alternates between, with whether each is of marks."""
    return ((marked, "".join(run)) for marked, run in groupby(text, lambda character: category(character) == "Mn"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Corpus", "mark_runs"]
