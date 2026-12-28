"""Builds of a declared face: an original imported, redrawn step by step to the face, and compiled to a UFO and a font whose metrics are measured on its own text."""

from dataclasses import dataclass
from enum import auto, StrEnum
lazy from collections.abc import Collection
lazy import copy
lazy from datetime import UTC
lazy from functools import partial, reduce
lazy from io import BytesIO

lazy from expression import Error, Ok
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
lazy from ufo2ft.constants import OPENTYPE_CATEGORIES_KEY, OPENTYPE_META_KEY, TRUETYPE_INSTRUCTIONS_KEY
lazy import ufoLib2.objects
lazy from ufoLib2.objects.info import GaspBehavior, GaspRangeRecord

lazy from rasm.records.faults import Fault, Faults, Outcome, Reason
lazy from rasm.typography.compiled import CompiledFont
lazy from rasm.typography.corpora import Corpus
lazy from rasm.typography.drawing import metrics
lazy from rasm.typography.drawing.anchors import anchored
lazy from rasm.typography.drawing.characters import completed
lazy from rasm.typography.drawing.cleanup import cleaned
lazy from rasm.typography.drawing.digits import penned
lazy from rasm.typography.drawing.joins import joined
lazy from rasm.typography.drawing.marks import annotated, marked
lazy from rasm.typography.drawing.ornaments import encoded
lazy from rasm.typography.drawing.scale import scaled
lazy from rasm.typography.drawing.spacing import spaced
lazy from rasm.typography.drawing.tails import shortened
lazy from rasm.typography.drawing.word_ligatures import worded
lazy from rasm.typography.faces import Face, OrnamentFace
lazy from rasm.typography.metrics import VerticalMetrics
lazy from rasm.typography.sources.features import FeatureWriter
lazy from rasm.typography.sources.glyphs import Glyph, Role, Source
lazy from rasm.typography.sources.importing import imported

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
    WORD_LIGATURES = auto()


@dataclass(frozen=True, kw_only=True)
class Build:
    """Built face as the UFO holding its drawings and feature code, and the TrueType font compiled from it."""

    ufo: ufoLib2.Font
    font: CompiledFont

    def remetered(self, metrics: VerticalMetrics, /) -> Build:
        """Returns the build at other line and Windows metrics, as a face takes the line of its family (`VerticalMetrics.aligned`)."""
        ufo = copy.copy(self.ufo)
        ufo.info = copy.copy(self.ufo.info)
        with BytesIO() as buffer, TTFont(BytesIO(self.font.data), lazy=True, recalcBBoxes=False, recalcTimestamp=False) as tables:
            metrics.write(tables, ufo.info)
            tables.save(buffer)
            return Build(ufo=ufo, font=CompiledFont(data=buffer.getvalue()))


# --- [OPERATIONS] -----------------------------------------------------------------------


def built(original: CompiledFont, face: Face | OrnamentFace, /, *, corpus: Corpus | None = None) -> Outcome[Build]:
    """Imports a font as a source of a face, draws it to the face, and compiles it.

    Args:
        original: Font whose drawings the face is built from.
        face: Face to build.
        corpus: Texts the drawing and the metrics are measured on, the ones of the face's languages where none are given.

    Returns:
        Ok(build), or the faults of the import, of the first step that refuses, or of the compile.
    """
    return imported(original, face).bind(partial(drawn, original=original, corpus=corpus)).bind(partial(compiled, corpus=corpus))


def drawn(source: Source, /, original: CompiledFont, *, corpus: Corpus | None = None, steps: Collection[Step] = tuple(Step)) -> Outcome[Source]:
    """Draws a source to its face.

    Args:
        source: Glyphs to redraw, imported or edited.
        original: Font the source was imported from, whose shaped text sets its clearances and spaces.
        corpus: Texts the steps measure, the ones of the face's languages where none are given.
        steps: Steps to run, every one by default, always in `Step` order.

    Returns:
        Ok(source), or the faults of the first step that refuses: `ABSENT` for a glyph it measures that the source lacks, `FAILED` for an outline skia-pathops refuses.
    """
    texts = source.face.coverage.corpus if corpus is None else corpus
    start: Outcome[Source] = Ok(source)
    return reduce(lambda held, step: held.bind(lambda source: _stepped(step, source, original, texts).map_error(partial(_named, step))), (step for step in Step if step in steps), start)


def _stepped(step: Step, source: Source, original: CompiledFont, corpus: Corpus, /) -> Outcome[Source]:
    try:
        match step, source.face:
            case Step.CLEANUP, face:
                return Ok(cleaned(source, face))
            case Step.ORNAMENTS, OrnamentFace() as face:
                return Ok(encoded(source, face))
            case Step.CHARACTERS, Face() as face:
                return Ok(completed(source, face))
            case Step.DIGITS, Face() as face:
                return Ok(penned(source, face))
            case Step.TAILS, Face() as face:
                return Ok(shortened(source, face))
            case Step.MARKS, Face() as face:
                return marked(source, face)
            case Step.QURANIC_MARKS, Face() as face:
                return annotated(source, face, original)
            case Step.JOINS, Face() as face:
                return joined(source, face)
            case Step.SCALE, Face() as face:
                return scaled(source, face, original, corpus)
            case Step.ANCHORS, Face() as face:
                return anchored(source, face, original, corpus)
            case Step.SPACING, Face() as face:
                return spaced(source, face, original, corpus)
            case Step.WORD_LIGATURES, Face() as face:
                return worded(source, face, original)
            case _:
                return Ok(source)
    except PathOpsError as error:
        return Error(Fault.of(Reason.FAILED, source.face.postscript, error))


def _named(step: Step, faults: Faults, /) -> Faults:
    """Names the step that refused in each fault."""
    head, *rest = (copy.replace(fault, member=step.value if fault.member is None else f"{fault.member} ({step})") for fault in faults)
    return (head, *rest)


def compiled(source: Source, /, *, corpus: Corpus | None = None) -> Outcome[Build]:
    """Compiles a source as it stands, equal sources giving equal bytes.

    Args:
        source: Glyphs, anchors and lookups to compile.
        corpus: Texts the vertical metrics are measured on, the ones of the face's languages where none are given.

    Returns:
        Ok(build), `FAILED` for feature code fontTools refuses, a layout table past its offsets, or a font ttfautohint refuses.
    """
    try:
        return Ok(_compiled(copy.replace(source, metrics=metrics.heights(source, source.face)), source.face.coverage.corpus if corpus is None else corpus))
    except (PathOpsError, FeatureLibError, OTLOffsetOverflowError, TAError) as error:
        return Error(Fault.of(Reason.FAILED, source.face.postscript, error))


def _compiled(source: Source, corpus: Corpus, /) -> Build:
    """Writes a source's UFO, its style map and `STAT` values read from its weight class and slant, compiles it, and measures its vertical metrics on the result."""
    face, regular, bold = source.face, 400, 700
    weight, italic = face.weight if isinstance(face, Face) else regular, source.metrics.italic_angle != 0
    slope = "Italic" if italic else "Roman"
    upright = face.style.removesuffix(slope).strip() or "Regular"
    writer = FeatureWriter(source=source)
    ufo = ufoLib2.Font(
        layers=ufoLib2.objects.LayerSet.from_iterable((ufoLib2.objects.Layer(glyphs=list(map(_native, source.glyphs))),)),
        features=ufoLib2.objects.Features(writer.substitutions),
        info=ufoLib2.objects.Info(
            familyName=face.typographic,
            styleName=face.style,
            styleMapFamilyName=face.typographic if weight in {regular, bold} else f"{face.typographic} {upright}",
            styleMapStyleName=" ".join((*(("bold",) if weight == bold else ()), *(("italic",) if italic else ()))) or "regular",
            versionMajor=source.info.version[0],
            versionMinor=source.info.version[1],
            copyright=source.info.copyright,
            openTypeNameDesigner=source.info.designer,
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
            openTypeOS2Type=[2],
            openTypeHeadCreated=f"{source.info.created.astimezone(UTC):%Y/%m/%d %H:%M:%S}",
            openTypeHeadFlags=[0, 1],
            openTypeHeadLowestRecPPEM=source.metrics.lowest_ppem,
            openTypeGaspRangeRecords=[GaspRangeRecord(rangeMaxPPEM=0xFFFF, rangeGaspBehavior=list(GaspBehavior))],
        ),
    )
    languages = {"slng": list(source.scripts), **({"dlng": [face.script.code]} if isinstance(face, Face) else {})}
    ufo.lib.update({
        **({OPENTYPE_CATEGORIES_KEY: {glyph.name.text: glyph.role.category for glyph in source.glyphs}} if any(glyph.role in {Role.MARK, Role.LIGATURE} for glyph in source.glyphs) else {}),
        TRUETYPE_INSTRUCTIONS_KEY: {"formatVersion": "1", "controlValueProgram": "PUSHW[ ] 511 SCANCTRL[ ] PUSHB[ ] 4 SCANTYPE[ ]"},
        **({OPENTYPE_META_KEY: languages} if source.scripts else {}),
    })
    ufo.glyphOrder = list(ufo.keys())
    tables = compileTTF(ufo, featureWriters=[writer], removeOverlaps=True, overlapsBackend="pathops", reverseDirection=True, useProductionNames=False, ftConfig={COMPRESSION_LEVEL: 9})
    metrics.measured(source, face, CompiledFont.of_tables(tables), corpus).write(tables, ufo.info)
    buildStatTable(
        tables,
        [
            {"tag": "wght", "name": "Weight", "values": [{"value": weight, "name": upright, "flags": ELIDABLE_AXIS_VALUE_NAME * (weight == regular)}]},
            {"tag": "ital", "name": "Italic", "values": [{"value": int(italic), "name": slope, "flags": ELIDABLE_AXIS_VALUE_NAME * (not italic)}]},
        ],
        macNames=False,
    )
    tables["head"].modified, tables.recalcTimestamp = tables["head"].created, False
    with BytesIO() as buffer:
        tables.save(buffer)
        return Build(ufo=ufo, font=CompiledFont(data=_hinted(source, buffer.getvalue())))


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

__all__ = ["Build", "Step", "built", "compiled", "drawn"]
