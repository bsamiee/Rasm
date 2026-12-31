"""Field types bounded where a msgspec decoder reads them."""

import math
import sys
from typing import Annotated

import msgspec

# --- [TYPES] ----------------------------------------------------------------------------

type Finite = Annotated[float, msgspec.Meta(ge=-sys.float_info.max, le=sys.float_info.max)]
type Unit = Annotated[float, msgspec.Meta(ge=0.0, le=1.0)]
type Percent = Annotated[float, msgspec.Meta(ge=0.0, le=100.0)]
type Positive = Annotated[float, msgspec.Meta(ge=sys.float_info.min, le=sys.float_info.max)]
type NonNegative = Annotated[float, msgspec.Meta(ge=0.0, le=sys.float_info.max)]
type AtLeastOne = Annotated[float, msgspec.Meta(ge=1.0, le=sys.float_info.max)]
type Bearing = Annotated[float, msgspec.Meta(ge=-math.pi, le=math.pi)]
type Inclination = Annotated[float, msgspec.Meta(ge=-math.pi / 2.0, le=math.pi / 2.0)]

type Count = Annotated[int, msgspec.Meta(ge=1)]

type Name = Annotated[str, msgspec.Meta(min_length=1)]
type Identifier = Annotated[str, msgspec.Meta(pattern=r"\A[a-z][a-z0-9]*(?:_[a-z0-9]+)*\Z")]

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AtLeastOne", "Bearing", "Count", "Finite", "Identifier", "Inclination", "Name", "NonNegative", "Percent", "Positive", "Unit"]
