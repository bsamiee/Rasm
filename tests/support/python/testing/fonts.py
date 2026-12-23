"""Drawn in-memory TrueType probes with deterministic metrics and OpenType features."""

from collections.abc import Collection, Iterable, Mapping
from functools import lru_cache
from hashlib import blake2s
from io import BytesIO, StringIO
from itertools import chain, groupby
import re
from unicodedata import normalize

from expression.collections import seq
from fontTools import agl
from fontTools.feaLib.ast import FeatureBlock, GlyphClass, LanguageSystemStatement, SingleSubstStatement
from fontTools.feaLib.builder import addOpenTypeFeatures
from fontTools.feaLib.parser import Parser
from fontTools.fontBuilder import FontBuilder
from fontTools.misc.timeTools import timestampSinceEpoch
from fontTools.pens.ttGlyphPen import TTGlyphPen

# --- [VALUES] ---------------------------------------------------------------------------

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
    (0x06A9, ("D", "GAF")),
    (0x06AF, ("D", "GAF")),
    (0x06CC, ("D", "FARSI YEH")),
)
_LETTER_CODES = frozenset(code for code, _ in _ARABIC_LETTERS)
_POSITIONS = ("isol", "init", "medi", "fina")

# --- [TYPES] ----------------------------------------------------------------------------

type _Contour = tuple[int, int, int, int] | tuple[tuple[int, int], ...]
type _Drawing = tuple[int, tuple[_Contour, ...]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def _polygon(contour: _Contour, /) -> tuple[tuple[int, int], ...]:
    match contour:
        case (int(xmin), int(ymin), int(xmax), int(ymax)):
            points = ((xmin, ymin), (xmin, ymax), (xmax, ymax), (xmax, ymin))
        case _:
            points = contour
    return () if len(points) < 2 else points[:-1] if points[0] == points[-1] else points


def _pen(contours: tuple[_Contour, ...], /) -> TTGlyphPen:
    pen = TTGlyphPen(outputImpliedClosingLine=True)

    def trace(points: tuple[tuple[int, int], ...], /) -> None:
        pen.moveTo(points[0])
        seq.iter(pen.lineTo)(points[1:])
        pen.closePath()

    seq.iter(trace)(filter(None, map(_polygon, contours)))
    return pen


def _validate_scalars(codes: Iterable[int], /) -> None:
    match sorted(code for code in codes if not 0 <= code <= 0x10FFFF or 0xD800 <= code <= 0xDFFF):
        case []:
            return
        case invalid:
            raise ValueError(f"Expected Unicode scalar values, got {', '.join(f'{code:#x}' for code in invalid)}")


def _variation_selector(code: int, /) -> bool:
    return code in {0x180B, 0x180C, 0x180D, 0x180F} or 0xFE00 <= code <= 0xFE0F or 0xE0100 <= code <= 0xE01EF


def _names(family: str, style: str, revision: float, /) -> dict[str, str]:
    full_name = f"{family} {style}"
    family_part, style_part = (re.sub(r"[^a-zA-Z0-9-]", "", normalize("NFKD", part)) for part in (family, style))
    candidate = f"{family_part}-{style_part}"
    postscript = candidate if family_part and style_part and len(candidate) <= 63 else f"{family_part[:50] or 'Probe'}-{blake2s(full_name.encode(), digest_size=6).hexdigest()}"
    return {"familyName": family, "styleName": style, "uniqueFontIdentifier": postscript, "fullName": full_name, "version": f"Version {revision:.3f}", "psName": postscript}


def _form(tag: str, pairs: tuple[tuple[str, str], ...], /) -> FeatureBlock:
    originals, replacements = zip(*pairs, strict=True)
    feature = FeatureBlock(tag)
    feature.statements = [SingleSubstStatement([GlyphClass(originals)], [GlyphClass(replacements)], [], [], forceChain=False)]
    return feature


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


def _character_map(
    names: Collection[str], cmap: tuple[tuple[int, str], ...] | None, variations: tuple[tuple[tuple[int, int], str | None], ...], /
) -> tuple[dict[int, str], list[tuple[int, int, str | None]] | None]:
    encoding = dict(cmap) if cmap is not None else {ord(code): name for name in names if "." not in name and len(code := agl.toUnicode(name)) == 1}
    _validate_scalars(chain(encoding, (code for (code, _), _ in variations)))
    missing = {*encoding.values(), *(name for _, name in variations if name is not None)}.difference(names)
    selectors = {selector for (_, selector), _ in variations if not _variation_selector(selector)}
    bases = {code for (code, _), name in variations if name is None} - encoding.keys()
    faults = tuple(
        f"{problem} {values}"
        for problem, values in (
            ("Character map references missing glyphs", ", ".join(sorted(missing))),
            ("Invalid Unicode variation selectors", ", ".join(f"{code:#x}" for code in sorted(selectors))),
            ("Default Unicode variations require cmap entries for", ", ".join(f"U+{code:04X}" for code in sorted(bases))),
        )
        if values
    )
    match faults:
        case ():
            return encoding, [(code, selector, name) for (code, selector), name in variations] or None
        case _:
            raise ValueError("\n".join(faults))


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
    encoding, uvs = _character_map(drawings.keys(), cmap, variations)
    outlines = {name: _pen(contours).glyph() for name, (_, contours) in drawings.items()}
    words = style.casefold().split()
    bold, italic = "bold" in words, "italic" in words
    builder = FontBuilder(1000, isTTF=True)
    epoch = timestampSinceEpoch(0)
    revision = 1.0
    builder.updateHead(created=epoch, modified=epoch, macStyle=bold | (italic << 1), fontRevision=revision)
    builder.setupGlyphOrder(list(drawings))
    builder.setupCharacterMap(encoding, uvs=uvs)
    builder.setupGlyf(outlines)
    builder.setupHorizontalMetrics({name: (advance, outlines[name].xMin) for name, (advance, _) in drawings.items()})
    builder.setupHorizontalHeader(ascent=ascent, descent=descent)
    builder.setupNameTable(_names(family, style, revision))
    builder.setupOS2(
        sTypoAscender=ascent, sTypoDescender=descent, usWinAscent=ascent, usWinDescent=-descent, usWeightClass=700 if bold else 400, fsSelection=italic | (bold << 5) | ((not (bold or italic)) << 6)
    )
    builder.setupPost()
    _layout(builder, drawings.keys(), features)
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

    Returns:
        Compiled TrueType bytes.
    """
    compile_font = _drawn if re.search(r"include\s*\(", features) else _cached_font
    encoding = None if cmap is None else tuple(sorted(cmap.items()))
    selectors = () if variations is None else tuple(sorted(variations.items()))
    return compile_font(tuple(glyphs.items()), encoding, selectors, features, family, style, ascent, descent)


def probe_font(letter_count: int, /, *, with_features: bool, required: Iterable[int] = ()) -> tuple[bytes, dict[int, tuple[str, str]], tuple[int, ...]]:
    """Returns a Perso-Arabic font, joining rows, and selected letters in glyph order.

    Required letters come first in repertoire order and can exceed `letter_count`. Additional letters fill the count up to the available repertoire.

    Raises:
        ValueError: The count is negative or a required codepoint is outside the repertoire.
    """
    wanted = frozenset(required)
    _validate_scalars(wanted)
    match letter_count, sorted(wanted - _LETTER_CODES):
        case count, _ if count < 0:
            raise ValueError(f"Letter count must be nonnegative, got {count}")
        case _, [first, *rest]:
            raise ValueError(f"Unsupported required letters {', '.join(f'U+{code:04X}' for code in (first, *rest))}")
        case _:
            chosen = sorted(_ARABIC_LETTERS, key=lambda row: row[0] not in wanted)[: max(letter_count, len(wanted))]
    joinings = {0x0640: ("C", "No_Joining_Group"), **dict(chosen)}
    forms: dict[str, _Drawing] = {
        f"uni{code:04X}{suffix}": (advance, ((left_bearing, 0, advance - right_bearing, top), *dot))
        for index, (code, (joining, group)) in enumerate(chosen)
        for width, top in ((360 + (index % 5) * 60, 680 if group == "ALEF" else 240 + (index % 4) * 90),)
        for suffix, advance, left_bearing, right_bearing in (
            ("", width, 20, 20),
            *(((".fina", width, 20, 0),) if with_features else ()),
            *(((".init", width - 40, 0, 20), (".medi", width - 60, 0, 0)) if with_features and joining == "D" else ()),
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
    features = f"languagesystem arab dflt;\n{ligature}" if with_features else ""
    return draw_ttf(glyphs, features=features, family="BenchProbe"), joinings, tuple(code for code, _ in chosen)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["draw_ttf", "probe_font"]
