"""One drawing step over the harness's probe fonts, and contours measured apart from the library."""

from collections.abc import Callable
import math

from fontTools.pens.statisticsPen import StatisticsPen
import pathops
import pytest

from rasm.fonts.builds import drawn, Step
from rasm.fonts.faces import Face, OrnamentFace
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.sources.glyphs import Source
from rasm.fonts.sources.importing import imported
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def stepped() -> Callable[[Face | OrnamentFace, bytes, Step], Source]:
    """Returns the drawing of one step over a freshly imported probe font."""
    return lambda face, data, step: settled(imported(OpenTypeFont(data=data), face).bind(lambda source: drawn(source, steps=(step,))))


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
