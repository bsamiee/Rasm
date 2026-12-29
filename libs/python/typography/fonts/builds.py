"""Builds of a declared face: an original imported, redrawn step by step to the face, and compiled to a UFO and a font whose metrics are measured on its own text."""

from collections.abc import Callable
from enum import auto
from typing import Protocol
lazy from collections.abc import Collection
lazy import copy
lazy from datetime import UTC
lazy from functools import partial, reduce
lazy from io import BytesIO

import msgspec
lazy from expression import Error, Ok
lazy from expression.collections import seq
lazy from fontTools import unicodedata
lazy from fontTools.feaLib.error import FeatureLibError
lazy from fontTools.otlLib.builder import buildStatTable
lazy from fontTools.otlLib.optimize.gpos import COMPRESSION_LEVEL
lazy from fontTools.ttLib import TTFont
lazy from fontTools.ttLib.tables.otBase import OTLOffsetOverflowError
lazy from fontTools.varLib.instancer.names import ELIDABLE_AXIS_VALUE_NAME
lazy from pathops import PathOpsError
lazy from ttfautohint import TAError, ttfautohint
lazy from ufo2ft import compileTTF
lazy from ufo2ft.constants import FEATURE_WRITERS_KEY, OPENTYPE_CATEGORIES_KEY, OPENTYPE_META_KEY, TRUETYPE_INSTRUCTIONS_KEY
lazy import ufoLib2.objects
lazy from ufoLib2.objects.info import GaspBehavior, GaspRangeRecord

from rasm.fonts.drawing.anchors import anchored
from rasm.fonts.drawing.characters import completed, penned, worded
from rasm.fonts.drawing.cleanup import cleaned
from rasm.fonts.drawing.clearing import cleared
from rasm.fonts.drawing.joins import joined, shortened
from rasm.fonts.drawing.marks import annotated, marked
from rasm.fonts.drawing.metrics import heights, measured, scaled
from rasm.fonts.drawing.ornaments import encoded
from rasm.fonts.drawing.spacing import spaced
from rasm.fonts.faces import Face, OrnamentFace
from rasm.fonts.sources.glyphs import Glyph, Role, Source
from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.records.structs import FieldEnum
lazy from rasm.fonts.opentype import INFO_NAMES, OpenTypeFont, VerticalMetrics
lazy from rasm.fonts.sources.features import FeatureWriter, LayoutCompiler
lazy from rasm.fonts.sources.importing import imported
lazy from rasm.fonts.sources.lookups import gathered

# --- [TYPES] ----------------------------------------------------------------------------


class _Hinter(Protocol):
    """Hints a TrueType buffer with the source date and script preserved."""

    def __call__(self, *, in_buffer: bytes, no_info: bool, epoch: int, default_script: str) -> bytes: ...


class Step(FieldEnum):
    """Steps that draw a source to its face, in the order they run. An ornament face takes `ORNAMENTS` and `CLEANUP`, a text face every other one."""

    ORNAMENTS = auto(), None, encoded
    CHARACTERS = auto(), completed, None
    DIGITS = auto(), penned, None
    TAILS = auto(), shortened, None
    CLEANUP = auto(), cleaned, cleaned
    MARKS = auto(), marked, None
    QURANIC_MARKS = auto(), annotated, None
    JOINS = auto(), joined, None
    SCALE = auto(), scaled, None
    ANCHORS = auto(), anchored, None
    SPACING = auto(), spaced, None
    CLEARANCE = auto(), cleared, None
    WORD_LIGATURES = auto(), worded, None

    _text: Callable[[Source, Face], Outcome[Source]] | None
    _ornaments: Callable[[Source, OrnamentFace], Outcome[Source]] | None

    def __call__(self, source: Source, /) -> Outcome[Source]:
        """Draws this step on a source whose face takes it, naming the step in each fault."""
        try:
            match source.face:
                case Face() as face if self._text is not None:
                    held = self._text(source, face)
                case OrnamentFace() as face if self._ornaments is not None:
                    held = self._ornaments(source, face)
                case _:
                    return Ok(source)
        except PathOpsError as error:
            return Error(Fault.of(Reason.FAILED, f"{source.face.postscript} {self}", error))
        return held.map_error(self._named)

    def _named(self, faults: Faults, /) -> Faults:
        head, *rest = (copy.replace(fault, member=f"{fault.member} ({self})") for fault in faults)
        return head, *rest


class Build(msgspec.Struct, frozen=True, kw_only=True):
    """Built face as the UFO holding its drawings and feature code, and the TrueType font compiled from it."""

    ufo: ufoLib2.Font
    font: OpenTypeFont

    @staticmethod
    def of(source: Source, /) -> Outcome[Build]:
        """Compiles a source as it stands and measures its line on the face's texts, equal sources giving equal bytes.

        Returns:
            Ok(build), `FAILED` for an outline skia-pathops refuses, feature code fontTools refuses, a layout table past its offsets, or a font ttfautohint refuses.
        """
        try:
            return Ok(_compiled(copy.replace(source, metrics=heights(source)), ttfautohint))
        except (PathOpsError, FeatureLibError, OTLOffsetOverflowError, TAError) as error:
            return Error(Fault.of(Reason.FAILED, source.face.postscript, error))

    @staticmethod
    def from_font(original: OpenTypeFont, face: Face | OrnamentFace, /, *, steps: Collection[Step] = tuple(Step)) -> Outcome[Build]:
        """Imports a font as a source of a face, draws it to the face, and compiles it.

        Args:
            original: Font whose drawings the face is built from.
            face: Face to build.
            steps: Steps to draw, the others leaving what the original holds.

        Returns:
            Ok(build), or the faults of the import, of the first step that refuses, or of the compile.
        """
        return imported(original, face).bind(partial(drawn, steps=steps)).bind(Build.of)

    def with_metrics(self, metrics: VerticalMetrics, /) -> Build:
        """Returns the build at other line and Windows metrics, as a face takes the line of its family (`VerticalMetrics.aligned`)."""
        ufo = copy.copy(self.ufo)
        ufo.info = copy.copy(self.ufo.info)
        with BytesIO() as buffer, TTFont(BytesIO(self.font.data), lazy=True, recalcBBoxes=False, recalcTimestamp=False) as tables:
            _metered(metrics, tables, ufo.info)
            tables.save(buffer)
            return Build(ufo=ufo, font=OpenTypeFont(data=buffer.getvalue()))


# --- [OPERATIONS] -----------------------------------------------------------------------


def drawn(source: Source, /, *, steps: Collection[Step] = tuple(Step)) -> Outcome[Source]:
    """Draws a source, imported or edited, to its face.

    Args:
        source: Glyphs to redraw. Its original's shaped text sets the clearances and spaces.
        steps: Steps to run, always in `Step` order.

    Returns:
        Ok(source), or the faults of the first step that refuses: `ABSENT` for a glyph it measures that the source lacks, `FAILED` for an outline skia-pathops refuses.
    """
    start: Outcome[Source] = Ok(source)
    return reduce(lambda held, step: held.bind(step), (step for step in Step if step in steps), start)


def _compiled(source: Source, hint: _Hinter, /) -> Build:
    """Writes a source's UFO, its style map and `STAT` values read from its weight class and slant, compiles it, and measures its vertical metrics on the result."""
    face, regular, bold = source.face, 400, 700
    weight, italic = face.weight if isinstance(face, Face) else regular, source.metrics.italic_angle != 0
    slope = "Italic" if italic else "Roman"
    upright = face.style.removesuffix(slope).strip() or "Regular"
    ufo = ufoLib2.Font(
        layers=ufoLib2.objects.LayerSet.from_iterable((ufoLib2.objects.Layer(glyphs=list(map(_native, source.glyphs))),)),
        info=ufoLib2.objects.Info(
            familyName=face.typographic,
            styleName=face.style,
            styleMapFamilyName=face.typographic if weight in {regular, bold} else f"{face.typographic} {upright}",
            styleMapStyleName=" ".join(style for style, active in (("bold", weight == bold), ("italic", italic)) if active) or "regular",
            versionMajor=source.info.version[0],
            versionMinor=source.info.version[1],
            openTypeOS2VendorID=source.info.vendor,
            unitsPerEm=source.upem,
            ascender=source.metrics.ascender,
            descender=source.metrics.descender,
            xHeight=source.metrics.x_height or None,
            capHeight=source.metrics.cap_height or None,
            italicAngle=source.metrics.italic_angle,
            openTypeHheaCaretOffset=source.metrics.caret_offset,
            openTypeOS2TypoLineGap=0,
            openTypeOS2WinAscent=source.metrics.win_ascent,
            openTypeOS2WinDescent=source.metrics.win_descent,
            openTypeOS2WeightClass=weight,
            openTypeOS2WidthClass=face.width if isinstance(face, Face) else None,
            openTypeOS2Selection=[7, 8],
            openTypeOS2Type=list(source.info.embedding),
            openTypeHeadCreated=f"{source.info.created.astimezone(UTC):%Y/%m/%d %H:%M:%S}",
            openTypeHeadFlags=[0, 1],
            openTypeHeadLowestRecPPEM=source.metrics.lowest_ppem,
            openTypeGaspRangeRecords=[GaspRangeRecord(rangeMaxPPEM=0xFFFF, rangeGaspBehavior=list(GaspBehavior))],
        ),
    )
    seq.iter(lambda row: setattr(ufo.info, INFO_NAMES[row[0]], row[1]))(source.info.names.items())
    languages = {"slng": list(source.scripts), **({"dlng": [face.script.code]} if isinstance(face, Face) else {})}
    ufo.lib.update({
        **({OPENTYPE_CATEGORIES_KEY: {glyph.name.text: glyph.role.category for glyph in source.glyphs}} if any(glyph.role in {Role.MARK, Role.LIGATURE} for glyph in source.glyphs) else {}),
        TRUETYPE_INSTRUCTIONS_KEY: {"formatVersion": "1", "controlValueProgram": "PUSHW[ ] 511 SCANCTRL[ ] PUSHB[ ] 4 SCANTYPE[ ]"},
        **({OPENTYPE_META_KEY: languages} if source.scripts else {}),
        FEATURE_WRITERS_KEY: [],
    })
    ufo.glyphOrder = list(ufo.keys())
    compiled = OpenTypeFont.of_tables(
        compileTTF(
            ufo,
            featureWriters=[FeatureWriter(source=copy.replace(source, lookups=gathered(source.lookups)))],
            featureCompilerClass=LayoutCompiler,
            removeOverlaps=True,
            overlapsBackend="pathops",
            reverseDirection=True,
            useProductionNames=False,
            ftConfig={COMPRESSION_LEVEL: 9},
        )
    )
    with TTFont(BytesIO(compiled.data), recalcTimestamp=False) as tables, BytesIO() as buffer:
        _metered(measured(source, compiled), tables, ufo.info)
        buildStatTable(
            tables,
            [
                {"tag": "wght", "name": "Weight", "values": [{"value": weight, "name": upright, "flags": ELIDABLE_AXIS_VALUE_NAME * (weight == regular)}]},
                {"tag": "ital", "name": "Italic", "values": [{"value": int(italic), "name": slope, "flags": ELIDABLE_AXIS_VALUE_NAME * (not italic)}]},
            ],
            macNames=False,
        )
        head = vars(tables["head"])
        head["modified"] = head["created"]
        tables.save(buffer)
        data = buffer.getvalue()
        if isinstance(face, Face) and face.hinted:
            data = hint(in_buffer=data, no_info=True, epoch=round(source.info.created.timestamp()), default_script=unicodedata.script(chr(face.script.stem)).lower())
        return Build(ufo=ufo, font=OpenTypeFont(data=data))


def _metered(metrics: VerticalMetrics, tables: TTFont, info: ufoLib2.objects.Info, /) -> None:
    """Writes line and Windows metrics into a font's `hhea` and `OS/2` tables and the UFO info beside it, so the two agree."""
    hhea, os2 = tables["hhea"], tables["OS/2"]
    info.ascender = hhea.ascent = metrics.ascender
    info.descender = hhea.descent = metrics.descender
    info.openTypeOS2WinAscent, info.openTypeOS2WinDescent = metrics.win_ascent, metrics.win_descent
    vars(os2).update(sTypoAscender=metrics.ascender, sTypoDescender=metrics.descender, usWinAscent=metrics.win_ascent, usWinDescent=metrics.win_descent)


def _native(glyph: Glyph, /) -> ufoLib2.objects.Glyph:
    native = ufoLib2.objects.Glyph(glyph.name.text, width=glyph.advance, unicodes=sorted(glyph.codes), anchors=[ufoLib2.objects.Anchor(anchor.x, anchor.y, anchor.name) for anchor in glyph.anchors])
    glyph.draw(native.getPen())
    return native


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Build", "Step", "drawn"]
