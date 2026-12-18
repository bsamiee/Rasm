"""Drawn in-memory TrueType probes with deterministic metrics and OpenType features."""

from collections.abc import Iterable, Mapping, Sequence
from functools import lru_cache
from hashlib import blake2s
from io import BytesIO, StringIO
import re
from unicodedata import normalize

from fontTools import agl
from fontTools.feaLib.ast import FeatureBlock, GlyphName, LanguageSystemStatement, SingleSubstStatement
from fontTools.feaLib.builder import addOpenTypeFeatures
from fontTools.feaLib.parser import Parser
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib.tables._g_l_y_f import Glyph

# --- [TYPES] ----------------------------------------------------------------------------

type _Contour = tuple[int, int, int, int] | tuple[tuple[int, int], ...]
type _Drawing = tuple[int, tuple[_Contour, ...]]

# --- [CONSTANTS] ------------------------------------------------------------------------

_ARABIC_LETTERS: tuple[tuple[int, tuple[str, str]], ...] = (
    (0x0627, ("R", "ALEF")),
    (0x0628, ("D", "BEH")),
    (0x062A, ("D", "BEH")),
    (0x062C, ("D", "HAH")),
    (0x062F, ("R", "DAL")),
    (0x0631, ("R", "REH")),
    (0x0633, ("D", "SEEN")),
    (0x0635, ("D", "SAD")),
    (0x0639, ("D", "AIN")),
    (0x0641, ("D", "FEH")),
    (0x0642, ("D", "QAF")),
    (0x0644, ("D", "LAM")),
    (0x0645, ("D", "MEEM")),
    (0x0646, ("D", "NOON")),
    (0x0647, ("D", "HEH")),
    (0x0648, ("R", "WAW")),
    (0x064A, ("D", "YEH")),
    (0x067E, ("D", "BEH")),
    (0x0686, ("D", "HAH")),
    (0x06A9, ("D", "KAF")),
    (0x06AF, ("D", "KAF")),
    (0x06CC, ("D", "FARSI_YEH")),
)
_LETTER_CODES = frozenset(code for code, _ in _ARABIC_LETTERS)
_POSITIONS = ("isol", "init", "medi", "fina")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _polygon(contour: _Contour, /) -> tuple[tuple[int, int], ...]:
    match contour:
        case (int(xmin), int(ymin), int(xmax), int(ymax)):
            return ((xmin, ymin), (xmin, ymax), (xmax, ymax), (xmax, ymin))
        case _:
            return contour


def _glyph(contours: Sequence[_Contour], /) -> Glyph:
    pen = TTGlyphPen(None)
    for head, *tail in filter(None, map(_polygon, contours)):
        pen.moveTo(head)
        for point in tail:
            pen.lineTo(point)
        pen.closePath()
    return pen.glyph()


def _validate_scalars(codes: Iterable[int], /) -> None:
    if invalid := sorted(code for code in codes if not 0 <= code <= 0x10FFFF or 0xD800 <= code <= 0xDFFF):
        raise ValueError(f"Expected Unicode scalar values, got {', '.join(f'{code:#x}' for code in invalid)}")


def _variation_selector(code: int, /) -> bool:
    return code in {0x180B, 0x180C, 0x180D, 0x180F} or 0xFE00 <= code <= 0xFE0F or 0xE0100 <= code <= 0xE01EF


def _names(family: str, style: str, revision: float, /) -> dict[str, str]:
    full_name = f"{family} {style}"
    family_part, style_part = (re.sub(r"[^a-zA-Z0-9-]", "", normalize("NFKD", part)) for part in (family, style))
    postscript = f"{family_part}-{style_part}"
    if not family_part or not style_part or len(postscript) > 63:
        postscript = f"{family_part[:50] or 'Probe'}-{blake2s(full_name.encode(), digest_size=6).hexdigest()}"
    return {"familyName": family, "styleName": style, "uniqueFontIdentifier": postscript, "fullName": full_name, "version": f"Version {revision:.3f}", "psName": postscript}


def _layout(builder: FontBuilder, names: Sequence[str], features: str, /) -> None:
    mappings = tuple((base, tag, glyph) for glyph in names for base, _, tag in (glyph.rpartition("."),) if tag in _POSITIONS and base in names)
    document = Parser(StringIO(features), glyphNames=names).parse()
    forms = tuple(
        (FeatureBlock(tag), rules)
        for tag in _POSITIONS
        if (rules := [SingleSubstStatement([GlyphName(base)], [GlyphName(glyph)], [], [], False) for base, position, glyph in mappings if position == tag])
    )
    for block, rules in forms:
        block.statements = rules
    index = max((offset + 1 for offset, statement in enumerate(document.statements) if isinstance(statement, LanguageSystemStatement)), default=0)
    document.statements[index:index] = [block for block, _ in forms]
    if document.statements:
        addOpenTypeFeatures(builder.font, document)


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
    encoding = dict(cmap) if cmap is not None else {ord(code): name for name, _ in glyphs if "." not in name and len(code := agl.toUnicode(name)) == 1}
    _validate_scalars(encoding)
    _validate_scalars(code for (code, _), _ in variations)
    if missing := sorted({*encoding.values(), *(name for _, name in variations if name is not None)} - drawings.keys()):
        raise ValueError(f"Character map references missing glyphs {', '.join(missing)}")
    if invalid_selectors := sorted({selector for (_, selector), _ in variations if not _variation_selector(selector)}):
        raise ValueError(f"Invalid Unicode variation selectors {', '.join(f'{code:#x}' for code in invalid_selectors)}")
    if missing_bases := sorted({code for (code, _), name in variations if name is None} - encoding.keys()):
        raise ValueError(f"Default Unicode variations require cmap entries for {', '.join(f'U+{code:04X}' for code in missing_bases)}")

    names = list(drawings)
    outlines = {name: _glyph(contours) for name, (_, contours) in drawings.items()}
    words = style.casefold().split()
    bold, italic = "bold" in words, "italic" in words
    builder = FontBuilder(1000, isTTF=True)
    builder.updateHead(created=2082844800, modified=2082844800, macStyle=bold | (italic << 1))
    builder.setupGlyphOrder(names)
    builder.setupCharacterMap(encoding, uvs=[(code, selector, name) for (code, selector), name in variations] or None)
    builder.setupGlyf(outlines)
    builder.setupHorizontalMetrics({name: (advance, outlines[name].xMin) for name, (advance, _) in drawings.items()})
    builder.setupHorizontalHeader(ascent=ascent, descent=descent)
    builder.setupNameTable(_names(family, style, builder.font["head"].fontRevision))
    builder.setupOS2(sTypoAscender=ascent, sTypoDescender=descent, usWinAscent=ascent, usWinDescent=-descent, usWeightClass=700 if bold else 400, fsSelection=italic | (bold << 5) | ((not (bold or italic)) << 6))
    builder.setupPost()
    _layout(builder, names, features)
    with BytesIO() as buffer:
        builder.save(buffer)
        return buffer.getvalue()


_cached_font = lru_cache()(_drawn)


def draw_ttf(
    glyphs: Mapping[str, _Drawing],
    /,
    *,
    cmap: Mapping[int, str] | None = None,
    variations: Mapping[tuple[int, int], str | None] | None = None,
    features: str = "",
    family: str = "Probe",
    style: str = "Regular",
    ascent: int = 800,
    descent: int = -300,
) -> bytes:
    """Draws a TrueType font from advances, rectangles or polygons, and OpenType feature code.

    Glyph IDs follow drawing order after `.notdef`. An omitted `cmap` derives character mappings from unsuffixed Adobe Glyph List names. Variation keys are `(base, selector)` pairs, with `None` selecting the base mapping.

    Drawn `.isol`, `.init`, `.medi`, and `.fina` glyphs substitute their drawn base under the declared language systems before custom features.
    """
    compile_font = _drawn if re.search(r"\binclude\b", features) else _cached_font
    return compile_font(tuple(glyphs.items()), None if cmap is None else tuple(sorted(cmap.items())), tuple(sorted(variations.items())) if variations else (), features, family, style, ascent, descent)


def probe_font(letter_count: int, /, *, with_features: bool, required: Iterable[int] = ()) -> tuple[bytes, dict[int, tuple[str, str]], tuple[int, ...]]:
    """Returns a Perso-Arabic font, joining rows, and selected letters in glyph order.

    Required letters come first in repertoire order and can exceed `letter_count`. Additional letters fill the count up to the available repertoire.
    """
    if letter_count < 0:
        raise ValueError(f"Letter count must be nonnegative, got {letter_count}")
    wanted = frozenset(required)
    _validate_scalars(wanted)
    if unsupported := wanted - _LETTER_CODES:
        raise ValueError(f"Unsupported required letters {', '.join(f'U+{code:04X}' for code in sorted(unsupported))}")
    selected = tuple(row for row in _ARABIC_LETTERS if row[0] in wanted)
    other = tuple(row for row in _ARABIC_LETTERS if row[0] not in wanted)
    chosen = (*selected, *other[: max(0, letter_count - len(selected))])
    joinings = {0x0640: ("D", "NO_JOINING_GROUP"), **dict(chosen)}
    forms: dict[str, _Drawing] = {
        f"uni{code:04X}{suffix}": (width - reduction, ((left, 0, right, top), *dot))
        for index, (code, (joining, group)) in enumerate(chosen)
        for width, top in ((360 + (index % 5) * 60, 680 if group == "ALEF" else 240 + (index % 4) * 90),)
        for dot in ((((width // 2 - 35, -210, width // 2 + 35, -140),) if index % 2 else ()),)
        for suffix, reduction, left, right in (
            ("", 0, 20, width - 20),
            *(((".fina", 0, 0, width - 10),) if with_features else ()),
            *(((".init", 40, 0, width - 40), (".medi", 60, 0, width - 60)) if with_features and joining == "D" else ()),
        )
    }
    marks: dict[str, _Drawing] = {
        "uni064E": (0, ((-45, 0, 45, 45),)),
        "uni064F": (0, ((-45, 0, 45, 55),)),
        "uni0650": (0, ((-55, -50, 55, 0),)),
        "uni0651": (0, ((-50, 0, 50, 60),)),
        "uni0653": (0, ((-150, 0, 150, 45),)),
    }
    has_lam_alef = with_features and {0x0644, 0x0627} <= joinings.keys()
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
        f"table GDEF {{ GlyphClassDef , [uni0644_uni0627], [{' '.join(marks)}], ; }} GDEF;\n"
        "feature rlig {\n"
        "  lookupflag IgnoreMarks;\n"
        "  sub [uni0644.init uni0644.medi] uni0627.fina by uni0644_uni0627;\n"
        "  subtable;\n"
        "  sub uni0644 uni0627 by uni0644_uni0627;\n"
        "} rlig;"
    ) if has_lam_alef else ""
    features = f"languagesystem arab dflt;\n{ligature}" if with_features else ""
    return draw_ttf(glyphs, features=features, family="BenchProbe"), joinings, tuple(code for code, _ in chosen)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["draw_ttf", "probe_font"]
