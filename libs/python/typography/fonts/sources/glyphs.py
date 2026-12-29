"""Glyphs a person can edit, with their outlines, components and anchors, and the font source holding them."""

from enum import auto, StrEnum
from functools import cache, cached_property
from typing import Self
lazy from collections.abc import Callable, Mapping
lazy import copy
lazy import unicodedata

from fontTools.misc.transform import Identity
import msgspec
lazy from expression import Option, option
lazy from expression.collections import seq
lazy from fontTools.pens.basePen import AbstractPen
lazy from fontTools.pens.filterPen import DecomposingFilterPen
lazy from fontTools.unicodedata import script

from rasm.fonts.faces import Face, OrnamentFace
from rasm.fonts.opentype import FontInfo, OpenTypeFont, VerticalMetrics
from rasm.fonts.sources.lookups import ChainedSubstitution, Lookup, Substitution
from rasm.fonts.sources.names import Form, GlyphName
from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.fonts.scripts.joining import cursive
lazy from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

SEAT_ANCHOR = "seat"

# --- [TYPES] ----------------------------------------------------------------------------

# --- [GLYPHS]


class Side(StrEnum):
    """Side of its base a mark attaches to, each value its base anchor name, its mark anchor prefixed by `_`."""

    ABOVE = "top"
    BELOW = "bottom"

    @classmethod
    def of(cls, code: int, /) -> Side:
        """Returns the side a mark's canonical combining class states, below for class 220 and the kasra and kasratan classes."""
        return cls.BELOW if unicodedata.combining(chr(code)) in {220, *map(unicodedata.combining, "ٍِ")} else cls.ABOVE


class Role(StrEnum):
    """Part a glyph plays in text.

    A sign is any spacing glyph no other role holds: punctuation, symbols, mathematical letters and letters of scripts that never join. A part is a glyph a font attaches as a mark though its character is none: a dot or spacer no character names, or a digit inside a number sign.
    """

    LETTER = auto()
    MARK = auto()
    PART = auto()
    LIGATURE = auto()
    DIGIT = auto()
    SIGN = auto()
    ORNAMENT = auto()
    SPACE = auto()
    CONTROL = auto()

    @property
    def category(self) -> str:
        """`public.openTypeCategories` token of the role, a space a base a mark can attach to."""
        match self:
            case Role.MARK | Role.LIGATURE:
                return self.value
            case Role.PART:
                return Role.MARK.value
            case Role.CONTROL:
                return "unassigned"
            case _:
                return "base"


class Anchor(msgspec.Struct, frozen=True, kw_only=True):
    """Named attachment point in the form the ufo2ft writers read (`top`, `_top`, `top_1`, `entry`, `caret_1`)."""

    name: str
    x: float
    y: float


class Component(msgspec.Struct, frozen=True, kw_only=True):
    """Reference to another glyph under an affine transform."""

    name: str
    transform: tuple[float, float, float, float, float, float] = Identity


class Glyph(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Glyph with the code points that map to it, its advance, outline, components and anchors, and whether the font it is from attaches it to others as a mark."""

    name: GlyphName
    advance: float
    codes: frozenset[int] = frozenset()
    outline: Outline = Outline()
    components: tuple[Component, ...] = ()
    anchors: tuple[Anchor, ...] = ()
    attached: bool = False

    @classmethod
    def of(cls, name: GlyphName, advance: float, /, *, outline: Outline | None = None, components: tuple[Component, ...] = ()) -> Self:
        """Returns a glyph of a name, mapped where the name is one code point's own."""
        return cls(
            name=name, advance=advance, codes=frozenset(name.codes) if len(name.codes) == 1 and name == GlyphName(stem=name.stem) else frozenset(), outline=outline or Outline(), components=components
        )

    @cached_property
    def role(self) -> Role:
        """Role the name states through its component count, its form, and the Unicode data of its code point."""
        codes = self.name.codes
        head = next(iter(codes), 0)
        match len(codes), self.name.form, unicodedata.category(chr(head)):
            case 0, _, _:
                return Role.SIGN if self.name.stem == ".notdef" else Role.PART if self.attached else Role.ORNAMENT
            case 1, Form.INIT | Form.MEDI | Form.FINA, _:
                return Role.LETTER
            case 1, _, "Mn" | "Me":
                return Role.MARK
            case 1, _, "Cf" if unicodedata.bidirectional(chr(head)) == "AN":
                return Role.SIGN
            case 1, _, "Cf" | "Cc":
                return Role.CONTROL
            case 1, _, "Zs":
                return Role.SPACE
            case 1, _, "Nd":
                return Role.PART if self.attached else Role.DIGIT
            case 1, _, "Co":
                return Role.ORNAMENT
            case 1, _, "Lo" | "Lm" if cursive(head):
                return Role.LETTER
            case 1, _, _:
                return Role.SIGN
            case _:
                return Role.LIGATURE

    def draw(self, pen: AbstractPen, /) -> None:
        """Draws the outline and the component references on a segment pen."""
        self.outline.draw(pen)
        seq.iter(lambda component: pen.addComponent(component.name, component.transform))(self.components)

    def decomposed(self, glyphs: Mapping[str, Glyph], /) -> Glyph:
        """Returns the glyph with its components drawn into its outline from a glyph set."""
        return copy.replace(self, outline=Outline.of(lambda pen: self.draw(DecomposingFilterPen(pen, glyphs))), components=()) if self.components else self

    def anchor(self, name: str, /) -> Option[Anchor]:
        """Returns the anchor with a name."""
        return option.of_optional(next((anchor for anchor in self.anchors if anchor.name == name), None))

    @property
    def joints(self) -> tuple[Anchor, ...]:
        """Points the glyph joins its neighbors at, `entry` toward the letter before it and `exit` toward the one after, none for one that joins at the edges of its advance."""
        return tuple(anchor for anchor in self.anchors if anchor.name in {"entry", "exit"})

    @property
    def seats(self) -> tuple[Anchor, ...]:
        """Points for the classes of marks of the original that `top` and `bottom` do not hold, those of parts among them."""
        return tuple(anchor for anchor in self.anchors if anchor.name.startswith(SEAT_ANCHOR))


# --- [SOURCES]


class Source(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Editable font: the face it is drawn to, the font it was imported from, its units per em, glyphs in glyph order, name records, metrics and lookups."""

    face: Face | OrnamentFace
    original: OpenTypeFont
    upem: int
    glyphs: tuple[Glyph, ...]
    info: FontInfo
    metrics: VerticalMetrics
    lookups: tuple[Lookup, ...] = ()

    @cached_property
    def substitutions(self) -> tuple[Substitution, ...]:
        """Direct and contextual substitutions in lookup order."""
        return tuple(*((lookup,) if isinstance(lookup, Substitution) else lookup.substitutions) for lookup in self.lookups if isinstance(lookup, (Substitution, ChainedSubstitution)))

    @cached_property
    def named(self) -> frozendict[str, Glyph]:
        """Glyphs by name."""
        return frozendict({glyph.name.text: glyph for glyph in self.glyphs})

    @cached_property
    def forms(self) -> frozendict[str, tuple[str, ...]]:
        """Glyph names by base, including contextual alternates in glyph order."""
        return frozendict(grouped((glyph.name.base, glyph.name.text) for glyph in self.glyphs))

    @cached_property
    def encoded(self) -> frozendict[int, str]:
        """Glyph names by the code point each is mapped at."""
        return frozendict({code: glyph.name.text for glyph in self.glyphs for code in glyph.codes})

    def key(self, code: int, form: Form | None = None, /) -> str:
        """Returns the name a code point is mapped at, in a form where one is given, or the name its glyph would take."""
        name = self.named[held].name if (held := self.encoded.get(code)) is not None else GlyphName(stem=(code,))
        return (name if form is None else copy.replace(name, form=form)).text

    @cached_property
    def scripts(self) -> tuple[str, ...]:
        """ISO 15924 scripts of the mapped code points, apart from common, inherited and unknown ones."""
        return tuple(sorted({held for code in self.encoded if (held := script(chr(code))) not in {"Zyyy", "Zinh", "Zzzz"}}))

    @cached_property
    def drawn(self) -> Callable[[str], Glyph]:
        """Glyph of a name with its components drawn into its outline."""
        named = self.named

        @cache
        def decomposed(name: str, /) -> Glyph:
            return named[name].decomposed(named)

        return decomposed

    def bounds(self, name: str, /) -> Box | None:
        """Returns the extent of a glyph's drawing, `None` for a blank or missing one."""
        return self.drawn(name).outline.bounds if name in self.named else None

    @cached_property
    def _roles(self) -> frozendict[Role, tuple[Glyph, ...]]:
        return frozendict(grouped((glyph.role, glyph) for glyph in self.glyphs))

    def by_role(self, role: Role, /) -> tuple[Glyph, ...]:
        """Returns the glyphs of a role in glyph order."""
        return self._roles.get(role, ())

    def replaced(self, *glyphs: Glyph) -> Source:
        """Returns the source with each glyph replacing the one of its name, or appended where no glyph holds it."""
        return copy.replace(self, glyphs=tuple((self.named | {glyph.name.text: glyph for glyph in glyphs}).values()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Anchor", "Component", "Glyph", "Role", "Side", "Source"]
