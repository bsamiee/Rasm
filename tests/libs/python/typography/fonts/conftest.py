"""One drawing step over the harness's probe fonts."""

from collections.abc import Callable

import pytest

from rasm.fonts.builds import drawn, Step
from rasm.fonts.faces import Face
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.sources.glyphs import Source
from rasm.fonts.sources.importing import imported
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def stepped() -> Callable[[Face, bytes, Step], Source]:
    """Returns the drawing of one step over a freshly imported probe font."""
    return lambda face, data, step: settled(imported(OpenTypeFont(data=data), face).bind(lambda source: drawn(source, steps=(step,))))
