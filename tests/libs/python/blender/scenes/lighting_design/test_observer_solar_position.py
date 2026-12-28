"""NREL topocentric solar coordinates."""

import datetime
import math

import numpy
import pytest

from rasm.lighting_design.solar import Site, SunPosition

# --- [TESTS] ----------------------------------------------------------------------------


def test_apparent_position_matches_nrel_reference_for_elevated_observer() -> None:
    """The Golden, Colorado observer in Appendix A.5 gives sub-millidegree coordinates."""
    site = Site(latitude=math.radians(39.742476), longitude=math.radians(-105.1786), altitude=1830.14, delta_t=datetime.timedelta(seconds=67))
    seconds = datetime.datetime(2003, 10, 17, 19, 30, 30, tzinfo=datetime.UTC).timestamp()
    geometric = SunPosition.at(site, numpy.full((1, 1), seconds))
    apparent = geometric.apparent(pressure=820.0, temperature=11.0)
    assert apparent.elevation.shape == apparent.azimuth.shape == (1, 1)
    assert math.degrees(apparent.elevation.item()) == pytest.approx(39.888378, abs=0.0003)
    assert math.degrees(apparent.azimuth.item()) % 360.0 == pytest.approx(194.340241, abs=0.0003)
    assert math.degrees(geometric.elevation.item()) == pytest.approx(39.872046, abs=0.0003)
