"""Seeded procedural glyph contours and in-memory TrueType Perso-Arabic probe fonts with zero binary blobs."""

from functools import cache
from io import BytesIO
import math

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from rasm_typography import Corpus, Face, Joining, Point, TextNaskh

# --- [CONSTANTS] ------------------------------------------------------------------------

NASKH_FACE = Face(family="BenchProbe", style="Regular", genre=TextNaskh())

_ARABIC_LETTERS: tuple[tuple[int, str, Joining, str], ...] = (
    (0x0627, "uni0627", Joining.RIGHT, "ALEF"),
    (0x0628, "uni0628", Joining.DUAL, "BEH"),
    (0x062A, "uni062A", Joining.DUAL, "BEH"),
    (0x062C, "uni062C", Joining.DUAL, "HAH"),
    (0x062F, "uni062F", Joining.RIGHT, "DAL"),
    (0x0631, "uni0631", Joining.RIGHT, "REH"),
    (0x0633, "uni0633", Joining.DUAL, "SEEN"),
    (0x0635, "uni0635", Joining.DUAL, "SAD"),
    (0x0639, "uni0639", Joining.DUAL, "AIN"),
    (0x0641, "uni0641", Joining.DUAL, "FEH"),
    (0x0642, "uni0642", Joining.DUAL, "QAF"),
    (0x0644, "uni0644", Joining.DUAL, "LAM"),
    (0x0645, "uni0645", Joining.DUAL, "MEEM"),
    (0x0646, "uni0646", Joining.DUAL, "NOON"),
    (0x0647, "uni0647", Joining.DUAL, "HEH"),
    (0x0648, "uni0648", Joining.RIGHT, "WAW"),
    (0x064A, "uni064A", Joining.DUAL, "YEH"),
    (0x067E, "uni067E", Joining.DUAL, "BEH"),
    (0x0686, "uni0686", Joining.DUAL, "HAH"),
    (0x06A9, "uni06A9", Joining.DUAL, "KAF"),
    (0x06AF, "uni06AF", Joining.DUAL, "KAF"),
    (0x06CC, "uni06CC", Joining.DUAL, "FARSI_YEH"),
)
_MARKS: tuple[tuple[int, str, tuple[int, int, int, int]], ...] = (
    (0x064E, "uni064E", (-45, 0, 45, 45)),
    (0x064F, "uni064F", (-45, 0, 45, 55)),
    (0x0650, "uni0650", (-55, -50, 55, 0)),
    (0x0651, "uni0651", (-50, 0, 50, 60)),
    (0x0653, "uni0653", (-150, 0, 150, 45)),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _rect_points(xmin: float, ymin: float, xmax: float, ymax: float, *, cw: bool = False) -> tuple[Point, ...]:
    ccw = (Point(x=xmin, y=ymin), Point(x=xmax, y=ymin), Point(x=xmax, y=ymax), Point(x=xmin, y=ymax))
    return ccw[::-1] if cw else ccw


def _arch_contour(index: int, *, quadratic: bool) -> tuple[Point, ...]:
    phase = (index % 17) * 14.0
    width = 240.0 + (index % 7) * 35.0
    height = 180.0 + (index % 5) * 45.0
    if not quadratic:
        return _rect_points(phase, 0.0, phase + width, height)
    return (
        Point(x=phase, y=0.0, on=True),
        Point(x=phase + width * 0.5, y=height * 1.4, on=False),
        Point(x=phase + width, y=0.0, on=True),
        Point(x=phase + width * 0.85, y=-height * 0.35, on=False),
        Point(x=phase + width * 0.15, y=-height * 0.35, on=False),
    )


@cache
def build_contours(count: int, *, quadratic: bool) -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Generates `count` deterministic glyph contour tuples (outer + optional hole/island) for outline benchmarks."""
    return tuple(
        (_arch_contour(index, quadratic=quadratic), _rect_points(40.0, 25.0, 130.0, 105.0, cw=True), *((_rect_points(60.0, 45.0, 110.0, 85.0),) if quadratic and index % 3 == 0 else ()))
        for index in range(count)
    )


@cache
def build_skeletons(count: int, *, quadratic: bool) -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Generates `count` open calligraphic stroke skeletons for `swept`, `extruded`, and `monoline` benchmarks."""
    return tuple(
        (
            (
                Point(x=0.0, y=0.0, on=True),
                Point(x=140.0 + (index % 9) * 18.0, y=260.0 * math.sin((index + 1) * 0.37) + 120.0, on=False),
                Point(x=320.0 + (index % 5) * 24.0, y=20.0 * math.cos(index * 0.5), on=True),
            ),
        )
        if quadratic
        else ((Point(x=0.0, y=0.0), Point(x=240.0 + (index % 7) * 20.0, y=90.0 + (index % 5) * 15.0)),)
        for index in range(count)
    )


@cache
def build_probe_font(letter_count: int, *, with_features: bool) -> tuple[bytes, frozendict[int, tuple[Joining, str]], Corpus]:
    """Builds an in-memory TrueType Perso-Arabic font with positional forms, lam-alef ligature, marks, and matching `Corpus`."""
    chosen = _ARABIC_LETTERS[: max(2, min(letter_count, len(_ARABIC_LETTERS)))]
    glyphs: dict[str, tuple[int, tuple[tuple[int, int, int, int], ...]]] = {"space": (300, ()), "x": (500, ((50, 0, 450, 512),)), "H": (600, ((50, 0, 550, 734),))}
    cmap: dict[int, str] = {0x0020: "space", 0x0078: "x", 0x0048: "H"}
    joinings: dict[int, tuple[Joining, str]] = {}
    init_rules: list[str] = []
    medi_rules: list[str] = []
    fina_rules: list[str] = []

    for index, (codepoint, name, joining, group) in enumerate(chosen):
        cmap[codepoint] = name
        joinings[codepoint] = (joining, group)
        width = 360 + (index % 5) * 60
        top = 680 if group == "ALEF" else (240 + (index % 4) * 90)
        dot: tuple[tuple[int, int, int, int], ...] = ((width // 2 - 35, -210, width // 2 + 35, -140),) if index % 2 == 1 else ()
        glyphs[name] = (width, ((20, 0, width - 20, top), *dot))
        if with_features:
            glyphs[f"{name}.fina"] = (width, ((0, 0, width - 10, top), *dot))
            fina_rules.append(f"sub {name} by {name}.fina;")
            if joining is Joining.DUAL:
                glyphs[f"{name}.init"] = (width - 40, ((0, 0, width - 40, top), *dot))
                glyphs[f"{name}.medi"] = (width - 60, ((0, 0, width - 60, top), *dot))
                init_rules.append(f"sub {name} by {name}.init;")
                medi_rules.append(f"sub {name} by {name}.medi;")

    for codepoint, mark_name, rect in _MARKS:
        cmap[codepoint] = mark_name
        glyphs[mark_name] = (0, (rect,))

    has_lam_alef = with_features and 0x0644 in cmap and 0x0627 in cmap
    if has_lam_alef:
        glyphs["uni0644_uni0627"] = (680, ((40, 0, 640, 120), (90, 0, 180, 700), (490, 0, 580, 700)))

    feature_blocks: list[str] = []
    if init_rules:
        feature_blocks.append(f"feature init {{ {' '.join(init_rules)} }} init;")
    if medi_rules:
        feature_blocks.append(f"feature medi {{ {' '.join(medi_rules)} }} medi;")
    if fina_rules:
        feature_blocks.append(f"feature fina {{ {' '.join(fina_rules)} }} fina;")
    if has_lam_alef:
        feature_blocks.append("feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;")

    order = [".notdef", *glyphs]
    builder = FontBuilder(1000, isTTF=True)
    builder.setupGlyphOrder(order)
    builder.setupCharacterMap(cmap)
    pens = {name: TTGlyphPen(None) for name in order}
    for name, (_, rects) in glyphs.items():
        for xmin, ymin, xmax, ymax in rects:
            pens[name].moveTo((xmin, ymin))
            pens[name].lineTo((xmin, ymax))
            pens[name].lineTo((xmax, ymax))
            pens[name].lineTo((xmax, ymin))
            pens[name].closePath()
    builder.setupGlyf({name: pen.glyph() for name, pen in pens.items()})
    builder.setupHorizontalMetrics({name: (advance, min((rect[0] for rect in rects), default=0)) for name in order for advance, rects in (glyphs.get(name, (500, ())),)})
    builder.setupHorizontalHeader(ascent=800, descent=-300)
    builder.setupNameTable({"familyName": "BenchProbe", "styleName": "Regular"})
    builder.setupOS2(usWinAscent=800, usWinDescent=300)
    builder.setupPost()
    if feature_blocks:
        builder.addOpenTypeFeatures("\n".join(feature_blocks))
    buffer = BytesIO()
    builder.save(buffer)

    chars = tuple(chr(codepoint) for codepoint, _, _, _ in chosen)
    words = tuple("".join(chars[(offset + pos) % len(chars)] for pos in range(4)) for offset in range(len(chars)))
    marked = tuple(f"{word[0]}\u064e{word[1]}\u0650{word[2:]}" for word in words[: max(4, len(words) // 2)])
    corpus = Corpus(
        prose=frozendict({"fa": (" ".join(words[:6]), " ".join(words))}),
        marked=marked,
        annotated=(),
        deep=(),
        words=words,
        digits=(),
        punctuation=(),
        joins=words[:6],
        seam=(),
        zwnj=(),
        ligatures=("\u0644\u0627",) if has_lam_alef else (),
        letters=tuple(codepoint for codepoint, _, _, _ in chosen),
        vowel_stacks=(),
        stacks=(),
    )
    return buffer.getvalue(), frozendict(joinings), corpus


@cache
def shaping_texts(count: int, *, rtl_marked: bool) -> tuple[str, ...]:
    """Builds `count` deterministic text runs for HarfBuzz shaping benchmarks."""
    base_words = ("\u0628\u0627\u0631\u0627\u0646", "\u0633\u0644\u0627\u0645", "\u0642\u0644\u0645", "\u0646\u0648\u0631", "\u0633\u0627\u06cc\u0647")
    marked_words = (
        "\u0628\u064e\u0627\u0631\u064e\u0627\u0646\u0650",
        "\u0633\u064e\u0644\u0627\u0645\u064f",
        "\u0642\u064e\u0644\u064e\u0645\u0650",
        "\u0646\u064f\u0648\u0631\u0653",
        "\u0633\u064e\u0627\u06cc\u0651\u064e\u0647",
    )
    pool = marked_words if rtl_marked else base_words
    return tuple(" ".join(pool[(index + slot) % len(pool)] for slot in range(6 if rtl_marked else 2)) for index in range(count))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NASKH_FACE", "build_contours", "build_probe_font", "build_skeletons", "shaping_texts"]
