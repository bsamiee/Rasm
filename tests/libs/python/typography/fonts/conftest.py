"""Text face and single drawing steps for probe fonts."""

from collections.abc import Callable

import pytest

from rasm.fonts.builds import Step
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.glyphs import Source
from rasm.fonts.sources.importing import imported
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def naskh() -> Face:
    """A text face with Persian shaping and no sample lines."""
    return Face(family="Probe", style="Regular", coverage=Coverage(texts=Corpus(prose=frozendict(fa=()))))


@pytest.fixture(scope="session")
def stepped(naskh: Face) -> Callable[[bytes, Step], Source]:
    """Returns the drawing of one step over a freshly imported probe font."""
    return lambda data, step: settled(imported(OpenTypeFont(data=data), naskh).bind(step))
