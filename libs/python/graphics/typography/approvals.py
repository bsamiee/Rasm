"""Approved shaping of a font, in the JSON Fontspector and fontbakery read as shaping tests."""

from functools import partial
from typing import Self
lazy from itertools import product

import msgspec
lazy from expression.extra.result import catch

lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.typography.compiled import CompiledFont
lazy from rasm.typography.corpora import Corpus

# --- [TYPES] ----------------------------------------------------------------------------


class ShapingTest(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Input text, the language it shapes under, and the glyph list its shaping must equal."""

    input: str
    expectation: str
    language: str | None = None


class ShapingConfiguration(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Glyphs no test may shape to."""

    forbidden_glyphs: tuple[str, ...] = ()


class ShapingTests(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Shaping tests of a font and what holds for all of them."""

    configuration: ShapingConfiguration = ShapingConfiguration()
    tests: tuple[ShapingTest, ...]

    @classmethod
    def of(cls, font: CompiledFont, corpus: Corpus, /) -> Self:
        """Records how a font shapes every corpus line under each corpus language, its missing glyph forbidden."""
        return cls(
            configuration=ShapingConfiguration(forbidden_glyphs=font.order[:1]),
            tests=tuple(ShapingTest(input=line, expectation=font.shaped(line, language=language).serialized, language=language) for line, language in product(corpus.lines, corpus.languages)),
        )

    @classmethod
    def decoded(cls, raw: bytes, /) -> Outcome[Self]:
        """Decodes shaping test JSON.

        Returns:
            Ok(tests), `INVALID` for malformed JSON or invalid field values.
        """
        return catch(msgspec.json.Decoder(cls).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, "shaping tests"))

    @property
    def encoded(self) -> bytes:
        """Indented JSON with sorted mapping keys and a final newline, equal records giving equal bytes."""
        return msgspec.json.format(msgspec.json.encode(self, order="deterministic")) + b"\n"

    def regressions(self, font: CompiledFont, /) -> tuple[tuple[str, str, str], ...]:
        """Returns each test a font shapes apart from its expectation and each forbidden glyph a test shapes to, as input, shaped glyphs, and bound."""
        forbidden = frozenset(self.configuration.forbidden_glyphs)
        runs = tuple((test, font.shaped(test.input, language=test.language)) for test in self.tests)
        return (
            *((test.input, run.serialized, test.expectation) for test, run in runs if run.serialized != test.expectation),
            *((test.input, name, "no forbidden glyph") for test, run in runs for name in run.names if name in forbidden),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ShapingConfiguration", "ShapingTest", "ShapingTests"]
