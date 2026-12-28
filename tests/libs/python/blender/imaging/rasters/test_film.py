"""Film development over exposure, and the table a compositor reads for it."""

from copy import replace

import numpy
import PyOpenColorIO

from rasm.rasters.color.film import Development, Film
from rasm.rasters.color.lattices import Lattice, Logarithmic
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_more_light_never_prints_darker_and_a_stop_of_exposure_doubles_it() -> None:
    """A gray ramp over 18 stops rises throughout, and exposing one stop more gives the print of twice the light."""
    film = Film(scales=(1.0, 1.0, 1.0), rotations=(0.0, 0.0, 0.0), saturation=1.0, black_point=0.0)
    ramp = numpy.repeat(numpy.exp2(numpy.linspace(-8.0, 10.0, 721)).astype(numpy.float32)[:, None], 3, axis=-1)
    printed = settled(film.developed(ramp))
    assert numpy.diff(printed[:, 0].astype(numpy.float64)).min() >= -1e-6
    pushed = settled(replace(film, pre_exposure=film.pre_exposure + 1.0).developed(ramp))
    numpy.testing.assert_allclose(pushed[:-40], printed[40:], atol=float(numpy.finfo(numpy.float32).eps))


def test_a_print_stays_displayable_for_any_light() -> None:
    """Negative light prints as black, and light past every highlight as no more than white."""
    printed = settled(Film().developed(numpy.array([[-10.0, -0.5, -1e-6], [0.0, 0.0, 0.0], [10.0, 100.0, 1e6], [1e30, 1e30, 1e30]], dtype=numpy.float32)))
    assert ((printed >= 0.0) & (printed <= 1.0)).all()
    numpy.testing.assert_array_equal(printed[0], printed[1])


def test_a_print_without_contrast_is_refused() -> None:
    """Where black and white print to one density, no black point can be measured."""
    flat = Film(low=50.0, negative=Development(exposure=-50.0, density=0.01), positive=Development(exposure=-50.0))
    refused(flat.developed(numpy.full((1, 3), 0.18, dtype=numpy.float32)), Reason.OUTSIDE)


def test_the_table_of_a_film_gives_its_colors_between_nodes() -> None:
    """OpenColorIO reads the baked cube close to the development itself over ten stops of mixed colors."""
    film = Film(lattice=Lattice(shaper=Logarithmic()))
    colors = numpy.exp2(numpy.random.default_rng(42).uniform(-5.0, 5.0, size=(32, 3))).astype(numpy.float32)
    tabled = colors.copy()
    PyOpenColorIO.Config.CreateRaw().getProcessor(settled(film.transform())).getDefaultCPUProcessor().applyRGB(tabled)
    numpy.testing.assert_allclose(tabled, settled(film.developed(colors)), atol=1.5e-2)
