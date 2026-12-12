"""Ordered face plans with rules resolved from face values, genre, and script."""

lazy import unicodedata

from .anchors import Anchors
from .digits import Digits
from .fits import Outlines
from .joins import Joins
from .locale import Locale
from .marks import Marks, QuranicMarks, WordSigns
from .metrics import Metrics, Records
from .ornaments import Ornaments
from .scale import Scale
from .spacing import Spacing
from .tails import Tails
lazy from ..faces.declaration import Advance, DotMatrix, Face, Faces, OrnamentFace, Sheared
lazy from ..requirements import Seam

# --- [TYPES] ----------------------------------------------------------------------------

type Rules = Ornaments | Locale | Digits | Tails | Outlines | Marks | QuranicMarks | Joins | Scale | Anchors | Spacing | WordSigns | Records

# --- [OPERATIONS] -----------------------------------------------------------------------


def planned(face: Faces, /) -> tuple[Rules | Metrics, ...]:
    """Returns a face's plan, each value the face's override or its genre's, each code point its script's, its slant from its shear, and its dotted letter where letters carry dots apart from their drawing, none for a dot-matrix genre or a pieced treatment."""
    match face:
        case Face(genre=genre, values=values, treatments=treatments):
            script, stack = genre.script, values.stack_gap if values.stack_gap is not None else genre.stack_gap
            dot = None if isinstance(genre, DotMatrix) or any(treatment.pieced for treatment in treatments) else script.dotted
            return (
                Locale(script=script, coverage=genre.coverage, dot=dot),
                Digits(script=script, zero=values.zero, advance=values.digit_advance or Advance.TABULAR, bearing=values.digit_bearing),
                *((Tails(script=script, length=values.tail, dot=dot),) if values.tail is not None else ()),
                Outlines(floor=values.nuqta_floor if values.nuqta_floor is not None else genre.nuqta_floor, spurs=genre.spurs, opened=values.counter, letters=script.counters, dot=dot),
                Marks(
                    script=script,
                    band=genre.mark,
                    ratio=values.mark,
                    floor=genre.mark_floor,
                    drawn=values.marks_drawn,
                    angle=values.fatha_angle,
                    length=values.fatha_length,
                    stack=stack,
                    open=values.ring_open,
                ),
                QuranicMarks(codes=frozenset(code for code in genre.coverage.required if unicodedata.category(chr(code)) == "Mn" and code not in script.recipes), script=script),
                Joins(overlap=Seam().overlap, kashida=script.kashida),
                Scale(script=script, height=values.alif if values.alif is not None else genre.alif, cap=genre.pitch[1]),
                Anchors(script=script, stack=stack, clearance=genre.clearance, dot=dot),
                Spacing(script=script, ratio=values.word_ratio or genre.word_ratio, band=genre.word_band, floor=genre.clearance),
                WordSigns(script=script, stack=stack),
                Metrics(pitch=genre.pitch),
                Records(lowest=values.lowest_ppem, letters=script.counters, stem=script.stem, slant=next((treatment.angle for treatment in treatments if isinstance(treatment, Sheared)), 0.0)),
            )
        case OrnamentFace(first=first):
            return (Ornaments(first=first), Outlines(sliver=0.001, snap=0.006), Metrics(pitch=None), Records())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Rules", "planned"]
