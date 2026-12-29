"""Builds of a declared face: an original imported, redrawn step by step to the face, and compiled to a UFO and a font whose metrics are measured on its own text."""

from collections.abc import Callable
from dataclasses import dataclass
from enum import auto, StrEnum
lazy from collections.abc import Collection
lazy import copy
lazy from datetime import UTC
lazy from functools import partial, reduce
lazy from io import BytesIO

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
lazy from rasm.fonts.opentype import INFO_NAMES, OpenTypeFont, VerticalMetrics
lazy from rasm.fonts.sources.features import FeatureWriter, LayoutCompiler
lazy from rasm.fonts.sources.importing import imported
lazy from rasm.fonts.sources.lookups import gathered

# --- [TYPES] ----------------------------------------------------------------------------


class Step(StrEnum):
    """Steps that draw a source to its face, in the order they run. An ornament face takes `ORNAMENTS` and `CLEANUP`, a text face every other one."""

    ORNAMENTS = auto()
    CHARACTERS = auto()
    DIGITS = auto()
    TAILS = auto()
    CLEANUP = auto()
    MARKS = auto()
    QURANIC_MARKS = auto()
    JOINS = auto()
    SCALE = auto()
    ANCHORS = auto()
    SPACING = auto()
    CLEARANCE = auto()
    WORD_LIGATURES = auto()


@dataclass(frozen=True, kw_only=True)
class Build:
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
            return Ok(_compiled(copy.replace(source, metrics=heights(source, source.face))))
        except (PathOpsError, FeatureLibError, OTLOffsetOverflowError, TAError) as error:
            return Error(Fault.of(Reason.FAILED, source.face.postscript, error))

    def with_metrics(self, metrics: VerticalMetrics, /) -> Build:
        """Returns the build at other line and Windows metrics, as a face takes the line of its family (`VerticalMetrics.aligned`)."""
        ufo = copy.copy(self.ufo)
        ufo.info = copy.copy(self.ufo.info)
        with BytesIO() as buffer, TTFont(BytesIO(self.font.data), lazy=True, recalcBBoxes=False, recalcTimestamp=False) as tables:
            _metered(metrics, tables, ufo.info)
            tables.save(buffer)
            return Build(ufo=ufo, font=OpenTypeFont(data=buffer.getvalue()))


# --- [VALUES] ---------------------------------------------------------------------------

_TEXT = frozendict[Step, Callable[[Source, Face], Outcome[Source]]]({
    Step.CHARACTERS: completed,
    Step.DIGITS: penned,
    Step.TAILS: shortened,
    Step.CLEANUP: cleaned,
    Step.MARKS: marked,
    Step.QURANIC_MARKS: annotated,
    Step.JOINS: joined,
    Step.SCALE: scaled,
    Step.ANCHORS: anchored,
    Step.SPACING: spaced,
    Step.CLEARANCE: cleared,
    Step.WORD_LIGATURES: worded,
})
_ORNAMENTS = frozendict[Step, Callable[[Source, OrnamentFace], Outcome[Source]]]({Step.ORNAMENTS: encoded, Step.CLEANUP: cleaned})

# --- [OPERATIONS] -----------------------------------------------------------------------


def built(original: OpenTypeFont, face: Face | OrnamentFace, /, *, steps: Collection[Step] = tuple(Step)) -> Outcome[Build]:
    """Imports a font as a source of a face, draws it to the face, and compiles it.

    Args:
        original: Font whose drawings the face is built from.
        face: Face to build.
        steps: Steps to draw, the others leaving what the original holds.

    Returns:
        Ok(build), or the faults of the import, of the first step that refuses, or of the compile.
    """
    return imported(original, face).bind(partial(drawn, steps=steps)).bind(Build.of)


def drawn(source: Source, /, *, steps: Collection[Step] = tuple(Step)) -> Outcome[Source]:
    """Draws a source, imported or edited, to its face.

    Args:
        source: Glyphs to redraw. Its original's shaped text sets the clearances and spaces.
        steps: Steps to run, always in `Step` order.

    Returns:
        Ok(source), or the faults of the first step that refuses: `ABSENT` for a glyph it measures that the source lacks, `FAILED` for an outline skia-pathops refuses.
    """
    start: Outcome[Source] = Ok(source)
    return reduce(lambda held, step: held.bind(partial(_stepped, step)), (step for step in Step if step in steps), start)


def _stepped(step: Step, source: Source, /) -> Outcome[Source]:
    try:
        match source.face:
            case Face() as face:
                held = _TEXT[step](source, face) if step in _TEXT else Ok(source)
            case OrnamentFace() as face:
                held = _ORNAMENTS[step](source, face) if step in _ORNAMENTS else Ok(source)
    except PathOpsError as error:
        return Error(Fault.of(Reason.FAILED, f"{source.face.postscript} {step}", error))
    return held.map_error(partial(_named, step))


def _named(step: Step, faults: Faults, /) -> Faults:
    """Names the step that refused in each fault."""
    head, *rest = (copy.replace(fault, member=f"{fault.member} ({step})") for fault in faults)
    return (head, *rest)


def _compiled(source: Source, /) -> Build:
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
            styleMapStyleName=" ".join((*(("bold",) if weight == bold else ()), *(("italic",) if italic else ()))) or "regular",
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
        _metered(measured(source, face, compiled), tables, ufo.info)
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
        return Build(ufo=ufo, font=OpenTypeFont(data=_hinted(source, buffer.getvalue())))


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


def _hinted(source: Source, data: bytes, /) -> bytes:
    match source.face:
        case Face(hinted=True, script=script):
            return bytes(ttfautohint(in_buffer=data, no_info=True, epoch=round(source.info.created.timestamp()), default_script=unicodedata.script(chr(script.stem)).lower()))
        case _:
            return data


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Build", "Step", "built", "drawn"]
