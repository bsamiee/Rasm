"""Drawn in-memory TrueType probes with deterministic metrics and OpenType features."""

from collections.abc import Iterable, Mapping
from functools import cache
from io import BytesIO

from fontTools import agl
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.recordingPen import replayRecording
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib.tables._g_l_y_f import Glyph

# --- [TYPES] ----------------------------------------------------------------------------

type _Contour = tuple[int, int, int, int] | tuple[tuple[int, int], ...]

# --- [CONSTANTS] ------------------------------------------------------------------------

_ARABIC_LETTERS: tuple[tuple[int, str, str, str], ...] = (
    (0x0627, "uni0627", "R", "ALEF"),
    (0x0628, "uni0628", "D", "BEH"),
    (0x062A, "uni062A", "D", "BEH"),
    (0x062C, "uni062C", "D", "HAH"),
    (0x062F, "uni062F", "R", "DAL"),
    (0x0631, "uni0631", "R", "REH"),
    (0x0633, "uni0633", "D", "SEEN"),
    (0x0635, "uni0635", "D", "SAD"),
    (0x0639, "uni0639", "D", "AIN"),
    (0x0641, "uni0641", "D", "FEH"),
    (0x0642, "uni0642", "D", "QAF"),
    (0x0644, "uni0644", "D", "LAM"),
    (0x0645, "uni0645", "D", "MEEM"),
    (0x0646, "uni0646", "D", "NOON"),
    (0x0647, "uni0647", "D", "HEH"),
    (0x0648, "uni0648", "R", "WAW"),
    (0x064A, "uni064A", "D", "YEH"),
    (0x067E, "uni067E", "D", "BEH"),
    (0x0686, "uni0686", "D", "HAH"),
    (0x06A9, "uni06A9", "D", "KAF"),
    (0x06AF, "uni06AF", "D", "KAF"),
    (0x06CC, "uni06CC", "D", "FARSI_YEH"),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _polygon(contour: _Contour, /) -> tuple[tuple[int, int], ...]:
    match contour:
        case (int(xmin), int(ymin), int(xmax), int(ymax)):
            return ((xmin, ymin), (xmin, ymax), (xmax, ymax), (xmax, ymin))
        case _:
            return contour


def _glyph(contours: Iterable[tuple[tuple[int, int], ...]], /) -> Glyph:
    pen = TTGlyphPen(None)
    replayRecording(tuple(step for head, *tail in contours for step in (("moveTo", (head,)), *(("lineTo", (point,)) for point in tail), ("closePath", ()))), pen)
    return pen.glyph()


@cache
def _drawn(glyphs: tuple[tuple[str, tuple[int, tuple[_Contour, ...]]], ...], cmap: tuple[tuple[int, str], ...] | None, features: str, family: str, style: str, ascent: int, descent: int, /) -> bytes:
    drawings = {".notdef": (500, ()), **dict(glyphs)}
    polygons = {name: tuple(map(_polygon, contours)) for name, (_, contours) in drawings.items()}
    forms = tuple(
        f"feature {feature} {{ {' '.join(rules)} }} {feature};"
        for feature in ("init", "medi", "fina")
        if (rules := tuple(f"sub {base} by {name};" for name, _ in glyphs if name.endswith(f".{feature}") and (base := name.split(".")[0]) in drawings))
    )
    builder = FontBuilder(1000, isTTF=True)
    builder.setupHead(unitsPerEm=1000, created=2082844800, modified=2082844800)
    builder.setupGlyphOrder(list(drawings))
    builder.setupCharacterMap(dict(cmap) if cmap is not None else {ord(code): name for name, _ in glyphs if "." not in name and len(code := agl.toUnicode(name)) == 1})
    builder.setupGlyf({name: _glyph(contours) for name, contours in polygons.items()})
    builder.setupHorizontalMetrics({name: (advance, min((x for contour in polygons[name] for x, _ in contour), default=0)) for name, (advance, _) in drawings.items()})
    builder.setupHorizontalHeader(ascent=ascent, descent=descent)
    builder.setupNameTable({"familyName": family, "styleName": style})
    builder.setupOS2(usWinAscent=ascent, usWinDescent=-descent)
    builder.setupPost()
    builder.addOpenTypeFeatures("\n".join((*forms, features)))
    buffer = BytesIO()
    builder.save(buffer)
    return buffer.getvalue()


def draw_ttf(
    glyphs: Mapping[str, tuple[int, tuple[_Contour, ...]]],
    /,
    *,
    cmap: Mapping[int, str] | None = None,
    features: str = "",
    family: str = "Probe",
    style: str = "Regular",
    ascent: int = 800,
    descent: int = -300,
) -> bytes:
    """Draws a 1000-unit TrueType font from glyph advances, rectangles or polygons, and feature code, each distinct drawing compiled once per process.

    Without `cmap`, each unsuffixed glyph name the Adobe Glyph List reads as one character maps that code point. Each `.init`, `.medi`, or `.fina` glyph whose base is drawn substitutes it under that feature, ahead of `features`.

    Returns:
        Serialized, deterministic TTF bytes.
    """
    return _drawn(tuple(glyphs.items()), None if cmap is None else tuple(cmap.items()), features, family, style, ascent, descent)


def probe_font(letter_count: int, /, *, with_features: bool, required: Iterable[int] = ()) -> tuple[bytes, dict[int, tuple[str, str]], tuple[int, ...]]:
    """Builds a Perso-Arabic font and returns bytes, UCD joining rows, and selected code points.

    Returns:
        Font data, joining type/group rows, and selected code points in glyph construction order.
    """
    wanted = frozenset(required)
    selected = tuple(row for row in _ARABIC_LETTERS if row[0] in wanted)
    other = tuple(row for row in _ARABIC_LETTERS if row[0] not in wanted)
    chosen = (*selected, *other[: max(0, letter_count - len(selected))])
    joinings = {0x0640: ("D", "NO_JOINING_GROUP"), **{codepoint: (joining, group) for codepoint, _, joining, group in chosen}}
    forms = tuple(
        (f"{name}{suffix}", width - reduction, ((left, 0, right, top), *dot))
        for index, (_, name, joining, group) in enumerate(chosen)
        for width, top in ((360 + (index % 5) * 60, 680 if group == "ALEF" else 240 + (index % 4) * 90),)
        for dot in ((((width // 2 - 35, -210, width // 2 + 35, -140),) if index % 2 else ()),)
        for suffix, reduction, left, right in (
            ("", 0, 20, width - 20),
            *(((".fina", 0, 0, width - 10),) if with_features else ()),
            *(((".init", 40, 0, width - 40), (".medi", 60, 0, width - 60)) if with_features and joining == "D" else ()),
        )
    )
    has_lam_alef = with_features and {0x0644, 0x0627} <= {codepoint for codepoint, _, _, _ in chosen}
    glyphs = {
        "space": (300, ()),
        "x": (500, ((50, 0, 450, 512),)),
        "H": (600, ((50, 0, 550, 734),)),
        "uni0640": (250, ((0, 0, 250, 80),)),
        **{name: (width, rects) for name, width, rects in forms},
        "uni064E": (0, ((-45, 0, 45, 45),)),
        "uni064F": (0, ((-45, 0, 45, 55),)),
        "uni0650": (0, ((-55, -50, 55, 0),)),
        "uni0651": (0, ((-50, 0, 50, 60),)),
        "uni0653": (0, ((-150, 0, 150, 45),)),
        **({"uni0644_uni0627": (680, ((40, 0, 640, 120), (90, 0, 180, 700), (490, 0, 580, 700)))} if has_lam_alef else {}),
    }
    rlig = "feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;" if has_lam_alef else ""
    return draw_ttf(glyphs, features=rlig, family="BenchProbe"), joinings, tuple(codepoint for codepoint, _, _, _ in chosen)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["draw_ttf", "probe_font"]
