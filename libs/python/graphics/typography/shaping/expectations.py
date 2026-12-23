"""Approved shaping expectations: the JSON record fontspector and fontbakery shaping tests read, the expectations a font's corpus runs yield, and the runs a build no longer shapes alike."""

from functools import partial
from typing import Self
lazy from itertools import product

import msgspec
lazy from expression.extra.result import catch

lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.typography.shaping.corpus import Corpus
lazy from rasm.typography.shaping.runs import Binary

# --- [TYPES] ----------------------------------------------------------------------------


class ShapingTest(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Input text, the language it shapes under, and the glyph list its shaping must equal."""

    input: str
    expectation: str
    language: str | None = None


class ShapingConfiguration(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Glyphs no shaped test may hold."""

    forbidden_glyphs: tuple[str, ...] = ()


class Expected(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Approved shaping of a font: one test per corpus line and language, and the glyphs no test may shape to."""

    configuration: ShapingConfiguration
    tests: tuple[ShapingTest, ...]

    @classmethod
    def of(cls, binary: Binary, corpus: Corpus, /) -> Self:
        """Records the serialization of every corpus line under each corpus language, script and direction guessed per line.

        Args:
            binary: Font whose shaping the expectations approve.
            corpus: Lines and languages to shape, a `None` language shaping under the font's default system.

        Returns:
            Expectations forbidding the font's glyph 0, one test per line and language.
        """
        return cls(
            configuration=ShapingConfiguration(forbidden_glyphs=binary.order[:1]),
            tests=tuple(ShapingTest(input=line, expectation=binary.shaped(line, language=language).serialized, language=language) for line, language in product(corpus.lines, corpus.languages)),
        )

    @classmethod
    def decoded(cls, raw: bytes, /) -> Outcome[Self]:
        """Decodes shaping JSON.

        Returns:
            Ok(expectations), `INVALID` fault for malformed JSON or invalid field values.
        """
        return catch(msgspec.json.Decoder(cls).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, "shaping expectations"))

    @property
    def encoded(self) -> bytes:
        """Indented JSON with sorted mapping keys and a final newline, equal records giving equal bytes."""
        return msgspec.json.format(msgspec.json.encode(self, order="deterministic")) + b"\n"

    def regressed(self, binary: Binary, /) -> tuple[tuple[str, str, str], ...]:
        """Each test a font shapes apart from its expectation, and each forbidden glyph a test shapes to, as input, measured glyphs, and bound."""
        forbidden = frozenset(self.configuration.forbidden_glyphs)
        runs = tuple((test, run.serialized, run.names) for test in self.tests for run in (binary.shaped(test.input, language=test.language),))
        return (
            *((test.input, shaped, test.expectation) for test, shaped, _ in runs if shaped != test.expectation),
            *((test.input, glyph, "no forbidden glyph") for test, _, glyphs in runs for glyph in glyphs if glyph in forbidden),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Expected", "ShapingConfiguration", "ShapingTest"]
