"""Text sizes, fonts and shadows, and lines of text broken, joined and ordered as they are read."""

from bisect import bisect_right
from collections.abc import Generator, Mapping
from contextlib import contextmanager
from functools import cache, lru_cache, reduce
from itertools import chain, pairwise, starmap
import re
from types import MappingProxyType
from typing import Final, Self
import unicodedata

from bidi import get_display
from bidi.mirror import MIRRORED
import blf
import bpy
import msgspec
from uniseg.graphemecluster import grapheme_cluster_boundaries
from uniseg.linebreak import line_break_units

from rasm.addons.rectangles import Rect
from rasm.addons.theme import Color, display_color, Metrics
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_SHADOW_LEVELS: Final = MappingProxyType({item.identifier: item.value for item in Descriptor.of(bpy.types.ThemeUserInterface, "text_shadow_type", bpy.types.EnumProperty).prop.enum_items_static})

_MARKS: Final = "".join(letter for letter in map(chr, range(0x0590, 0x0900)) if unicodedata.category(letter) == "Mn")
_LETTER: Final = re.compile(f"\u0644[{_MARKS}]*[\u0622\u0623\u0625\u0627]|.", re.DOTALL)
_MARKED: Final = re.compile(f"([{_MARKS}]+)(?![{_MARKS}])([\u05d0-\u08ff\ufb1d-\ufefc])")
_JOINER: Final = "\N{COMBINING GRAPHEME JOINER}"
_PAIRED: Final = f"[{re.escape(''.join(MIRRORED))}]"
_FACING: Final = re.compile(f"({_PAIRED}){_JOINER}|{_JOINER}({_PAIRED})")

# --- [TYPES] ----------------------------------------------------------------------------


class Shadow(msgspec.Struct, frozen=True, kw_only=True):
    """Text shadow with the offset in device pixels and a level accepted by `blf.shadow`."""

    color: Color
    offset: tuple[float, float]
    level: int = 0

    @classmethod
    def of(cls, metrics: Metrics) -> Self | None:
        """Reads the shadow the theme gives interface text, absent when it gives none."""
        ui = metrics.theme.user_interface
        match _SHADOW_LEVELS[ui.text_shadow_type]:
            case 0:
                return None
            case level:
                across, up = ui.text_shadow_offset
                return cls(level=level, color=display_color(ui.text_shadow_color), offset=(int(metrics.scaled(across)), int(metrics.scaled(up))))


class TextStyle(msgspec.Struct, frozen=True, kw_only=True):
    """How text is set. The size is the interface's widget text, another of the theme's font styles, or a number of device pixels.

    Text in a theme size takes the theme's shadow unless `shadow` states one or `None`. Lines longer than `wrap` device pixels break between words.
    """

    size: float | bpy.types.ThemeFontStyle | None = None
    shadow: Shadow | msgspec.UnsetType | None = msgspec.UNSET
    font: int = 0
    wrap: float | None = None
    clip: Rect | None = None
    rotation: float = 0.0
    monochrome: bool = False
    fallback: bool = True


WIDGET_TEXT: Final = TextStyle()

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def typeset(metrics: Metrics, style: TextStyle, themed: Shadow | None) -> Generator[None]:
    """Sets the font size and options of a style for the scope, with the theme's shadow where the style leaves it open."""
    font, clip = style.font, style.clip
    size = metrics.styles.widget if style.size is None else style.size
    shadow = style.shadow if style.shadow is not msgspec.UNSET else themed if isinstance(size, bpy.types.ThemeFontStyle) else None
    blf.size(font, metrics.font(size) if isinstance(size, bpy.types.ThemeFontStyle) else size)
    if shadow is not None:
        across, up = shadow.offset
        blf.shadow(font, shadow.level, *shadow.color)
        blf.shadow_offset(font, round(across), round(up))
    if clip is not None:
        blf.clipping(font, clip.x, clip.y, clip.right, clip.top)
    blf.rotation(font, style.rotation)
    options = ((blf.SHADOW, shadow is not None), (blf.CLIPPING, clip is not None), (blf.ROTATION, style.rotation != 0.0), (blf.MONOCHROME, style.monochrome), (blf.NO_FALLBACK, not style.fallback))
    flags = sum(flag for flag, enabled in options if enabled)
    blf.enable(font, flags)
    try:
        yield
    finally:
        blf.disable(font, flags)


# --- [LINES]


def set_lines(text: str, style: TextStyle, width: float | None = None) -> tuple[tuple[str, float], ...]:
    """Returns each line of a text as it is drawn, with its width under the size now set, cut at a character with an ellipsis past `width`."""

    def measured(line: str) -> float:
        return blf.dimensions(style.font, visual_order(line))[0]

    def broken(paragraph: str, limit: float) -> tuple[str, ...]:
        opening: tuple[str, ...] = ("",)

        def extended(lines: tuple[str, ...], unit: str) -> tuple[str, ...]:
            *done, last = lines
            return (*done, last + unit) if not last or measured((last + unit).rstrip()) <= limit else (*done, last.rstrip(), unit)

        return reduce(extended, line_break_units(paragraph), opening)

    def cut(line: str, limit: float) -> str:
        if measured(line) <= limit:
            return line
        ends = tuple(end for end in grapheme_cluster_boundaries(line) if end < len(line))
        kept = bisect_right(ends, limit, key=lambda end: measured(f"{line[:end]}…"))
        return f"{line[: ends[kept - 1]]}…" if kept else ""

    paragraphs = text.splitlines() or [""]
    lines = paragraphs if style.wrap is None else chain.from_iterable(broken(paragraph, style.wrap) for paragraph in paragraphs)
    return tuple((visual_order(line), measured(line)) for line in (lines if width is None else (cut(line, width) for line in lines)))


def line_heights(font: int, count: int) -> tuple[float, float]:
    """Returns the height of a capital under the size now set and the distance between baselines, 0 for a single line. Text placed by them keeps one baseline whatever its letters."""
    capital = blf.dimensions(font, "X")[1]
    if count < 2:
        return capital, 0.0
    blf.word_wrap(font, -1)
    blf.enable(font, blf.WORD_WRAP)
    try:
        return capital, blf.dimensions(font, "X\nX")[1] - capital
    finally:
        blf.disable(font, blf.WORD_WRAP)


# --- [SCRIPTS]


@lru_cache(maxsize=1024)
def visual_order(text: str, /) -> str:
    """Returns a line of text in the order it is drawn from left to right, its Arabic letters joined, as Blender's text engine draws one letter after another without either."""
    if not any(unicodedata.bidirectional(letter) in {"R", "AL", "AN"} for letter in text):
        return text
    held = re.sub(_PAIRED, rf"\g<0>{_JOINER}", _joined(text.replace(_JOINER, "")))
    faced = _FACING.sub(lambda found: found[1] or MIRRORED[found[2]], str(get_display(held)))
    ordered = _MARKED.sub(lambda found: found[2] + found[1][::-1], faced)
    return "".join(letter for letter in ordered if unicodedata.category(letter) != "Cf" or unicodedata.bidirectional(letter) == "AN")


def _joined(text: str, /) -> str:
    """Writes each Arabic letter in the form its neighbors give it."""
    forms, whole = _presentation_forms(), _LETTER.findall(text)
    letters = tuple("".join(part for part in letter if part not in _MARKS) for letter in whole)

    def joins(letter: str, form: str) -> bool:
        return letter in {"\N{ARABIC TATWEEL}", "\N{ZERO WIDTH JOINER}"} or form in forms.get(letter, {})

    links = tuple((first, second) for first, second in pairwise(index for index, letter in enumerate(letters) if letter) if joins(letters[first], "<initial>") and joins(letters[second], "<final>"))
    leading, trailing = frozenset(first for first, _ in links), frozenset(second for _, second in links)

    def shaped(index: int, letter: str) -> str:
        form = ("<isolated>", "<initial>", "<final>", "<medial>")[(index in leading) + 2 * (index in trailing)]
        return forms.get(letter, {}).get(form, letter) + "".join(part for part in whole[index] if part in _MARKS)

    return "".join(starmap(shaped, enumerate(letters)))


@cache
def _presentation_forms() -> Mapping[str, Mapping[str, str]]:
    """Returns the characters Unicode gives each Arabic letter, and each pair of lam and alef, by its place in a word."""
    decomposed = ((chr(code), unicodedata.decomposition(chr(code)).split()) for code in chain(range(0xFB50, 0xFC00), range(0xFE80, 0xFEFD)))
    rows = grouped(
        ("".join(chr(int(letter, 16)) for letter in letters), (form, shape))
        for shape, (form, *letters) in ((shape, parts) for shape, parts in decomposed if parts)
        if len(letters) == 1 or shape >= "\ufe80"
    )
    return MappingProxyType({text: MappingProxyType(dict(forms)) for text, forms in rows.items()})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Shadow", "TextStyle", "visual_order"]
