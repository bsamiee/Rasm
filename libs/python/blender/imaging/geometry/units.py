"""Angular and percentage field domains for imaging geometry and measurement."""

import math
from typing import Annotated

import msgspec

# --- [TYPES] ----------------------------------------------------------------------------

type Bearing = Annotated[float, msgspec.Meta(ge=-math.pi, le=math.pi)]
type Inclination = Annotated[float, msgspec.Meta(ge=-math.pi / 2.0, le=math.pi / 2.0)]
type Percent = Annotated[float, msgspec.Meta(ge=0.0, le=100.0)]

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bearing", "Inclination", "Percent"]
