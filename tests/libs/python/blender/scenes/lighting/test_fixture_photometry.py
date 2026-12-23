"""Measured disk placement and radiometry."""

import math

import pytest

from rasm.lighting.rigs.emitters import LightRole
from rasm.lighting.rigs.placement import Fixture
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("offset, location, radius, watts_per_pi", [((3.0, -4.0, 12.0), (3.0, 12.0, 4.0), 3.0, 890.0), ((3.0, -4.0, 0.0), (3.0, 0.0, 4.0), 12.0, 845.0)])
def test_fixture_places_a_measured_disk_at_its_actual_offset_and_power(offset: tuple[float, float, float], location: tuple[float, float, float], radius: float, watts_per_pi: float) -> None:
    """Both disks deliver five watts per square meter, including one with radius exceeding its axial distance."""
    watts = watts_per_pi * math.pi
    fixture = Fixture(role=LightRole.FILL, offset=offset, side=2.0 * radius, watts=watts, temperature=4800.0)
    light = settled(fixture.placed())
    assert light.location == pytest.approx(location)
    assert light.radius == pytest.approx(radius)
    assert light.irradiance == pytest.approx(5.0)
    assert settled(light.power) == pytest.approx(watts)
