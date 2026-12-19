"""Immutable empty corpus, planned-rule application, and independent contour measurements over the harness probe fonts."""

from collections.abc import Callable
import functools
import math

from fontTools.pens.statisticsPen import StatisticsPen
import pathops
import pytest

from rasm.testing.outcomes import settled
from rasm.typography.faces.declaration import Faces
from rasm.typography.faces.glyphs import Source
from rasm.typography.faces.importing import imported
from rasm.typography.faces.joining import Joinings
from rasm.typography.rules.plans import planned, Rules
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary

# --- [OPERATIONS] -----------------------------------------------------------------------


def _measured(draw: Callable[[StatisticsPen], None], /) -> tuple[float, float]:
    pen = StatisticsPen()
    draw(pen)
    middle, spread = (pen.varianceX + pen.varianceY) / 2, math.hypot((pen.varianceX - pen.varianceY) / 2, pen.covariance)
    return abs(float(pen.area)), math.sqrt((middle + spread) / (middle - spread))


def _outers(source: Source, name: str, /) -> tuple[tuple[float, float], ...]:
    path = pathops.Path()
    source.drawn(name).draw(path.getPen())
    return tuple(sorted(_measured(contour.draw) for contour in pathops.simplify(path, fix_winding=True, clockwise=False).contours if not contour.clockwise))


def _rebuild(face: Faces, data: bytes, kind: type[Rules], /, *, corpus: Corpus, joinings: Joinings = frozendict()) -> Source:
    original = Binary(data=data)
    rule = next(step for step in planned(face) if isinstance(step, kind))
    with original.tables:
        return settled(rule.applied(settled(imported(original, face, joinings)), original=original, corpus=corpus, joinings=joinings))


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def corpus() -> Corpus:
    """Returns an empty corpus to which cases add their shaping runs."""
    return Corpus(prose=frozendict({"fa": ()}), marked=(), annotated=(), deep=(), words=(), digits=(), punctuation=(), joins=(), seam=(), zwnj=(), ligatures=(), letters=(), vowel_stacks=(), stacks=())


@pytest.fixture(scope="session")
def rebuilt(corpus: Corpus) -> functools.partial[Source]:
    """Returns the planned rule application over a freshly imported probe."""
    return functools.partial(_rebuild, corpus=corpus)


@pytest.fixture(scope="session")
def outers() -> Callable[[Source, str], tuple[tuple[float, float], ...]]:
    """Returns the area and elongation of each outer contour, smallest first."""
    return _outers
