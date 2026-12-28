"""Bounds of each field type at and past its limits."""

import math
import sys

import msgspec
import pytest

from rasm.records.fields import AtLeastOne, Bearing, Count, Finite, Identifier, Inclination, Name, NonNegative, Percent, Positive, Unit

# --- [VALUES] ---------------------------------------------------------------------------

_SUBNORMAL = sys.float_info.min / 2.0

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "domain,accepted,rejected",
    [
        (Finite, (0.0, -0.0, sys.float_info.min, -sys.float_info.max, sys.float_info.max, _SUBNORMAL), (math.inf, -math.inf, math.nan)),
        (Unit, (0.0, -0.0, 0.5, 1.0), (math.nextafter(0.0, -1.0), math.nextafter(1.0, 2.0), math.inf, math.nan)),
        (Percent, (0.0, -0.0, 50.0, 100.0), (math.nextafter(0.0, -1.0), math.nextafter(100.0, 101.0), math.inf, math.nan)),
        (Positive, (sys.float_info.min, 1.0, sys.float_info.max), (0.0, -0.0, _SUBNORMAL, -sys.float_info.min, math.inf, math.nan)),
        (NonNegative, (0.0, -0.0, _SUBNORMAL, sys.float_info.min, sys.float_info.max), (math.nextafter(0.0, -1.0), math.inf, math.nan)),
        (AtLeastOne, (1.0, 2.5, sys.float_info.max), (math.nextafter(1.0, 0.0), math.inf, math.nan)),
        (Bearing, (-math.pi, 0.0, math.pi), (math.nextafter(-math.pi, -4.0), math.nextafter(math.pi, 4.0), math.inf, math.nan)),
        (Inclination, (-math.pi / 2.0, 0.0, math.pi / 2.0), (math.nextafter(-math.pi / 2.0, -2.0), math.nextafter(math.pi / 2.0, 2.0), math.inf, math.nan)),
        (Count, (1, 2, 10**9), (0, -1, 1.5)),
        (Name, ("a", " ", "scene_01"), ("",)),
        (Identifier, ("a", "rim_light2", "x_9"), ("", "Rim", "_rim", "rim_", "rim__light", "9rim", "rim-light", "rim\n", "نور")),
    ],
)
def test_domain_meta_bounds_accept_inclusive_limits_and_reject_outside_values(domain: object, accepted: tuple[object, ...], rejected: tuple[object, ...]) -> None:
    """Every domain alias accepts values up to and including its documented limits and refuses out-of-range, subnormal, non-finite, or wrong-arity values."""
    assert tuple(msgspec.convert(value, domain) for value in accepted) == accepted
    for value in rejected:
        with pytest.raises(msgspec.ValidationError, match=r"^Expected "):
            msgspec.convert(value, domain)
