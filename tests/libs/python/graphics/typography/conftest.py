"""An empty corpus, single drawing steps over the harness's probe fonts, and contours measured apart from the library."""

from collections.abc import Callable
import functools
import math

from fontTools.pens.statisticsPen import StatisticsPen
import pathops
import pytest

from rasm.testing.outcomes import settled
from rasm.typography.builds import drawn, Step
from rasm.typography.compiled import CompiledFont
from rasm.typography.corpora import Corpus
from rasm.typography.faces import Face, OrnamentFace
from rasm.typography.sources.glyphs import Source
from rasm.typography.sources.importing import imported

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def corpus() -> Corpus:
    """Returns a corpus of no text, shaped as Persian, to which cases add their runs."""
    return Corpus(prose=frozendict(fa=()))


@pytest.fixture(scope="session")
def stepped(corpus: Corpus) -> functools.partial[Source]:
    """Returns the drawing of one step over a freshly imported probe font."""
    return functools.partial(_stepped, corpus=corpus)


def _stepped(face: Face | OrnamentFace, data: bytes, step: Step, /, *, corpus: Corpus) -> Source:
    original = CompiledFont(data=data)
    return settled(drawn(settled(imported(original, face)), original, corpus=corpus, steps=(step,)))


@pytest.fixture(scope="session")
def outers() -> Callable[[Source, str], tuple[tuple[float, float], ...]]:
    """Returns the area and elongation of each outer contour of a glyph, smallest first."""
    return _outers


def _outers(source: Source, name: str, /) -> tuple[tuple[float, float], ...]:
    path = pathops.Path()
    source.drawn(name).outline.draw(path.getPen())
    return tuple(sorted(_measured(contour.draw) for contour in pathops.simplify(path, fix_winding=True, clockwise=False).contours if not contour.clockwise))


def _measured(draw: Callable[[StatisticsPen], None], /) -> tuple[float, float]:
    pen = StatisticsPen()
    draw(pen)
    middle, spread = (pen.varianceX + pen.varianceY) / 2, math.hypot((pen.varianceX - pen.varianceY) / 2, pen.covariance)
    return abs(float(pen.area)), math.sqrt((middle + spread) / (middle - spread))
