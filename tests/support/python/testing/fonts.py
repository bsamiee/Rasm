"""Drawn in-memory TrueType probes with deterministic metrics and OpenType features."""

from collections.abc import Collection, Iterable, Mapping
from functools import lru_cache
from io import BytesIO, StringIO
from itertools import groupby
import re
from types import MappingProxyType

from expression.collections import seq
from fontTools import agl
from fontTools.feaLib.ast import FeatureBlock, GlyphClass, LanguageSystemStatement, SingleSubstStatement
from fontTools.feaLib.builder import addOpenTypeFeatures
from fontTools.feaLib.parser import Parser
from fontTools.fontBuilder import FontBuilder
from fontTools.misc.timeTools import timestampSinceEpoch
from fontTools.pens.ttGlyphPen import TTGlyphPen

# --- [VALUES] ---------------------------------------------------------------------------

_LETTERS = (0x0627, 0x0628, 0x062A, 0x062C, 0x062F, 0x0631, 0x0633, 0x0635, 0x0639, 0x0641, 0x0642, 0x0644, 0x0645, 0x0646, 0x0647, 0x0648, 0x064A, 0x067E, 0x0686, 0x06A9, 0x06AF, 0x06CC)
_RIGHT_JOINING = frozenset((0x0627, 0x062F, 0x0631, 0x0648))
_POSITIONS = ("isol", "init", "medi", "fina")

# --- [TYPES] ----------------------------------------------------------------------------

type _Contour = tuple[int, int, int, int] | tuple[tuple[int, int], ...]
type _Drawing = tuple[int, tuple[_Contour, ...]]

# --- [OPERATIONS] -----------------------------------------------------------------------


@lru_cache
def _drawn(
    glyphs: tuple[tuple[str, _Drawing], ...],
    cmap: tuple[tuple[int, str], ...] | None,
    variations: tuple[tuple[tuple[int, int], str | None], ...],
    features: str,
    family: str,
    style: str,
    ascent: int,
    descent: int,
    /,
) -> bytes:
    drawings: dict[str, _Drawing] = {".notdef": (500, ()), **dict(glyphs)}
    encoding = dict(cmap) if cmap is not None else {ord(code): name for name in drawings if "." not in name and len(code := agl.toUnicode(name)) == 1}
    if missing := {*encoding.values(), *(name for _, name in variations if name is not None)}.difference(drawings):
        raise ValueError(f"Character map names glyphs nobody drew: {', '.join(sorted(missing))}")
    outlines = {name: _pen(contours).glyph() for name, (_, contours) in drawings.items()}
    words = style.casefold().split()
    bold, italic = "bold" in words, "italic" in words
    builder = FontBuilder(1000, isTTF=True)
    epoch = timestampSinceEpoch(0)
    builder.updateHead(created=epoch, modified=epoch, macStyle=bold | (italic << 1), fontRevision=1.0)
    builder.setupGlyphOrder(list(drawings))
    builder.setupCharacterMap(encoding, uvs=[(code, selector, name) for (code, selector), name in variations] or None)
    builder.setupGlyf(outlines)
    builder.setupHorizontalMetrics({name: (advance, outlines[name].xMin) for name, (advance, _) in drawings.items()})
    builder.setupHorizontalHeader(ascent=ascent, descent=descent)
    postscript = re.sub(r"[^\w-]", "", f"{family}-{style}", flags=re.ASCII)[:63]
    builder.setupNameTable({"familyName": family, "styleName": style, "uniqueFontIdentifier": postscript, "fullName": f"{family} {style}", "version": "Version 1.000", "psName": postscript})
    builder.setupOS2(
        sTypoAscender=ascent, sTypoDescender=descent, usWinAscent=ascent, usWinDescent=-descent, usWeightClass=700 if bold else 400, fsSelection=italic | (bold << 5) | ((not (bold or italic)) << 6)
    )
    builder.setupPost()
    _layout(builder, drawings.keys(), features)
    with BytesIO() as buffer:
        builder.save(buffer)
        return buffer.getvalue()


def _pen(contours: tuple[_Contour, ...], /) -> TTGlyphPen:
    pen = TTGlyphPen(outputImpliedClosingLine=True)

    def trace(points: tuple[tuple[int, int], ...], /) -> None:
        pen.moveTo(points[0])
        seq.iter(pen.lineTo)(points[1:])
        pen.closePath()

    seq.iter(trace)(filter(None, map(_polygon, contours)))
    return pen


def _polygon(contour: _Contour, /) -> tuple[tuple[int, int], ...]:
    match contour:
        case (int(xmin), int(ymin), int(xmax), int(ymax)):
            points = ((xmin, ymin), (xmin, ymax), (xmax, ymax), (xmax, ymin))
        case _:
            points = contour
    return () if len(points) < 2 else points[:-1] if points[0] == points[-1] else points


def _layout(builder: FontBuilder, names: Collection[str], features: str, /) -> None:
    positions = sorted(((tag, base, glyph) for glyph in names for base, _, tag in (glyph.rpartition("."),) if tag in _POSITIONS and base in names), key=lambda row: row[0])
    forms = {tag: _form(tag, tuple((base, glyph) for _, base, glyph in glyphs)) for tag, glyphs in groupby(positions, key=lambda row: row[0])}
    match features, forms:
        case "", empty if not empty:
            return
        case _:
            with StringIO(features) as source:
                document = Parser(source, glyphNames=names).parse()
            index = max((offset + 1 for offset, statement in enumerate(document.statements) if isinstance(statement, LanguageSystemStatement)), default=0)
            document.statements[index:index] = (forms[tag] for tag in _POSITIONS if tag in forms)
            addOpenTypeFeatures(builder.font, document)


def _form(tag: str, pairs: tuple[tuple[str, str], ...], /) -> FeatureBlock:
    originals, replacements = zip(*pairs, strict=True)
    feature = FeatureBlock(tag)
    feature.statements = [SingleSubstStatement([GlyphClass(originals)], [GlyphClass(replacements)], [], [], forceChain=False)]
    return feature


def draw_ttf(
    glyphs: Mapping[str, _Drawing],
    /,
    *,
    cmap: Mapping[int, str] | None = None,
    variations: Mapping[tuple[int, int], str | None] = MappingProxyType({}),
    features: str = "",
    family: str = "Probe",
    style: str = "Regular",
    ascent: int = 800,
    descent: int = -300,
) -> bytes:
    """Draws a TrueType font from advances, rectangles or polygons, and OpenType feature code.

    Glyph IDs follow drawing order after `.notdef`. An omitted `cmap` derives character mappings from unsuffixed Adobe Glyph List names. Variations name the glyph of a letter and the variation selector after it, or None where the letter keeps its own.

    Drawn `.isol`, `.init`, `.medi`, and `.fina` glyphs substitute their drawn base under the declared language systems before custom features.

    Returns:
        Compiled TrueType bytes.
    """
    return _drawn(tuple(glyphs.items()), None if cmap is None else tuple(sorted(cmap.items())), tuple(sorted(variations.items())), features, family, style, ascent, descent)


def probe_font(letter_count: int, /, *, required: Iterable[int] = ()) -> tuple[bytes, tuple[int, ...]]:
    """Returns a Perso-Arabic font with joining forms, marks and a lam-alef ligature, and its letters in glyph order.

    Required letters come first in repertoire order and can exceed `letter_count`. Additional letters fill the count up to the available repertoire.

    Raises:
        ValueError: A required letter is outside the repertoire.
    """
    wanted = frozenset(required)
    if unknown := wanted.difference(_LETTERS):
        raise ValueError(f"The repertoire holds no {', '.join(f'U+{code:04X}' for code in sorted(unknown))}")
    chosen = tuple(sorted(_LETTERS, key=lambda code: code not in wanted)[: max(letter_count, len(wanted))])
    forms: dict[str, _Drawing] = {
        f"uni{code:04X}{suffix}": (advance, ((left_bearing, 0, advance - right_bearing, top), *dot))
        for index, code in enumerate(chosen)
        for width, top in ((360 + (index % 5) * 60, 680 if code == 0x0627 else 240 + (index % 4) * 90),)
        for suffix, advance, left_bearing, right_bearing in (
            ("", width, 20, 20),
            (".fina", width, 20, 0),
            *(() if code in _RIGHT_JOINING else ((".init", width - 40, 0, 20), (".medi", width - 60, 0, 0))),
        )
        for dot in (((advance // 2 - 35, -210, advance // 2 + 35, -140),) if index % 2 else (),)
    }
    marks: dict[str, _Drawing] = {
        "uni064E": (0, ((-45, 0, 45, 45),)),
        "uni064F": (0, ((-45, 0, 45, 55),)),
        "uni0650": (0, ((-55, -50, 55, 0),)),
        "uni0651": (0, ((-50, 0, 50, 60),)),
        "uni0653": (0, ((-150, 0, 150, 45),)),
    }
    has_lam_alef = {0x0644, 0x0627} <= {*chosen}
    glyphs = {
        "space": (300, ()),
        "x": (500, ((50, 0, 450, 512),)),
        "H": (600, ((50, 0, 550, 734),)),
        "uni0640": (250, ((0, 0, 250, 80),)),
        **forms,
        **marks,
        **({"uni0644_uni0627": (680, ((40, 0, 640, 120), (90, 0, 180, 700), (490, 0, 580, 700)))} if has_lam_alef else {}),
    }
    ligature = (
        (
            f"table GDEF {{ GlyphClassDef , [uni0644_uni0627], [{' '.join(marks)}], ; }} GDEF;\n"
            "feature rlig {\n"
            "  lookupflag IgnoreMarks;\n"
            "  sub [uni0644.init uni0644.medi] uni0627.fina by uni0644_uni0627;\n"
            "  subtable;\n"
            "  sub uni0644 uni0627 by uni0644_uni0627;\n"
            "} rlig;"
        )
        if has_lam_alef
        else ""
    )
    return draw_ttf(glyphs, features=f"languagesystem arab dflt;\n{ligature}", family="BenchProbe"), chosen


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["draw_ttf", "probe_font"]
