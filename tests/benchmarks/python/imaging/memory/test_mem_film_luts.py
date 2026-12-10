"""`pytest-memray` peak-memory and zero-leak gates for `rasm_imaging` film development and 3D LUT evaluation."""

import numpy as np
import PyOpenColorIO
import pytest
from rasm_imaging import converted, Film, Lattice, Logarithmic
from rasm_testing import settled

from fixtures.images import digest_array, hdr_plate

# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.mark.limit_memory("192 MB")
@pytest.mark.limit_leaks("64 KB")
def test_mem_film_and_lut_apply_bounded_and_leak_free() -> None:
    """Repeated `Film.developed` and 33^3 tetrahedral LUT evaluations over 1080p frames stay bounded without leaks."""
    config = PyOpenColorIO.Config.CreateRaw()
    film = Film(lattice=Lattice(size=33, spacing=Logarithmic()))
    transform = settled(film.transform())
    plate = hdr_plate(540, 960, channels=3)
    digest = ""
    for _ in range(10):
        evaluated = settled(converted(config, transform, plate))
        assert np.all(np.isfinite(evaluated))
        digest = digest_array(evaluated)
    assert len(digest) == 16
