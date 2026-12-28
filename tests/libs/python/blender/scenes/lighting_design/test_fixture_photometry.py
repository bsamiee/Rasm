"""Lamps measured on set, their radiometry and the rig they give."""

import math

import pytest

from rasm.lighting_design.rigs.emitters import LightRole
from rasm.lighting_design.rigs.placement import Fixture, LUMENS_PER_WATT, Rig
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("offset, location, radius, watts_per_pi", [((3.0, -4.0, 12.0), (3.0, 12.0, 4.0), 3.0, 890.0), ((3.0, -4.0, 0.0), (3.0, 0.0, 4.0), 12.0, 845.0)])
def test_fixture_places_a_measured_disk_at_its_actual_offset_and_power(offset: tuple[float, float, float], location: tuple[float, float, float], radius: float, watts_per_pi: float) -> None:
    """Both disks deliver five watts per square meter, including one with radius exceeding its axial distance."""
    watts = watts_per_pi * math.pi
    light = settled(Fixture(role=LightRole.FILL, offset=offset, width=2.0 * radius, power=watts, temperature=4800.0).placed())
    assert light.location == pytest.approx(location)
    assert light.width == pytest.approx(2.0 * radius)
    assert light.irradiance == pytest.approx(5.0)
    assert settled(light.power) == pytest.approx(watts)


def test_measured_rig_states_the_key_in_lux_and_the_rest_in_stops_against_it() -> None:
    """The same lamp at twice the distance falls close to two stops, as its disk spans little of the view."""
    key = Fixture(role=LightRole.KEY, offset=(0.0, -10.0, 0.0), power=101.0 * math.pi, width=2.0)
    rig = Rig.measured(key, Fixture(role=LightRole.FILL, offset=(-20.0, 0.0, 0.0), power=101.0 * math.pi, width=2.0))
    assert rig.illuminance == pytest.approx(LUMENS_PER_WATT)
    assert [light.stops for light in rig.lights] == pytest.approx([0.0, math.log2(101.0 / 401.0)])
