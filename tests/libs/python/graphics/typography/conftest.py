"""Immutable empty corpus, planned-rule application, and independent contour measurements."""

from collections.abc import Callable, Mapping
import functools
import math
from typing import Protocol

from fontTools import agl
from fontTools.pens.statisticsPen import StatisticsPen
import pathops
import pytest

from rasm.testing import settled
from rasm.testing.fonts import draw_ttf
from rasm.typography.faces.declaration import Faces
from rasm.typography.faces.glyphs import Joining, Source
from rasm.typography.faces.importing import imported
from rasm.typography.rules.plans import planned, Rules
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary

# --- [TYPES] ----------------------------------------------------------------------------


class _Contour(Protocol):
    @property
    def area(self) -> float: ...

    def draw(self, pen: object) -> None: ...


# --- [OPERATIONS] -----------------------------------------------------------------------


def _outers(source: Source, name: str, /) -> tuple[tuple[float, float], ...]:
    path = pathops.Path()
    source.drawn(name).draw(path.getPen())

    def measured(contour: _Contour, /) -> tuple[float, float]:
        pen = StatisticsPen()
        contour.draw(pen)
        middle, spread = (pen.varianceX + pen.varianceY) / 2, math.hypot((pen.varianceX - pen.varianceY) / 2, pen.covariance)
        return float(contour.area), math.sqrt((middle + spread) / (middle - spread))

    return tuple(sorted(measured(contour) for contour in pathops.simplify(path, fix_winding=True, clockwise=False).contours if not contour.clockwise))


def _arabic_probe(glyphs: Mapping[str, tuple[int, tuple[tuple[int, int, int, int], ...]]], /, *, features: str = "") -> bytes:
    cmap = {ord(code): name for name in glyphs if "." not in name and len(code := agl.toUnicode(name)) == 1}
    forms = tuple(
        f"feature {feature} {{ {' '.join(rules)} }} {feature};"
        for feature in ("init", "medi", "fina")
        if (rules := tuple(f"sub {base} by {name};" for name in glyphs if name.endswith(f".{feature}") and (base := name.split(".")[0]) in glyphs))
    )
    return draw_ttf(glyphs, cmap, "\n".join((*forms, features)))


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def arabic_probe() -> functools.partial[bytes]:
    """Draws probes from canonical names, deriving Unicode cmap and joining-form substitutions."""
    return functools.partial(_arabic_probe)


@pytest.fixture(scope="session")
def corpus() -> Corpus:
    """Returns an empty corpus to which cases add their shaping runs."""
    return Corpus(prose=frozendict({"fa": ()}), marked=(), annotated=(), deep=(), words=(), digits=(), punctuation=(), joins=(), seam=(), zwnj=(), ligatures=(), letters=(), vowel_stacks=(), stacks=())


@pytest.fixture(scope="session")
def rebuilt(corpus: Corpus) -> functools.partial[Source]:
    """Returns the planned rule application over a freshly imported probe."""

    def rebuilding(face: Faces, data: bytes, kind: type[Rules], /, *, joinings: frozendict[int, tuple[Joining, str]] = frozendict(), corpus: Corpus = corpus) -> Source:
        rule = next(rule for rule in planned(face) if isinstance(rule, kind))
        return settled(rule.applied(settled(imported(data, face, joinings)), original=Binary(data=data), corpus=corpus, joinings=joinings))

    return functools.partial(rebuilding)


@pytest.fixture(scope="session")
def outers() -> Callable[[Source, str], tuple[tuple[float, float], ...]]:
    """Returns the area and elongation of each outer contour, smallest first."""
    return _outers
