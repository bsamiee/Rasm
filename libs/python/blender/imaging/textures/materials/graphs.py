"""Material graphs, the surfaces they form on and what surrounds those."""

from collections.abc import Mapping
from typing import Self

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.textures.materials.listing import Plane, Stage

# --- [TYPES] ----------------------------------------------------------------------------


class Material(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One stage with its controls, over the material it changes and, for a stage of two surfaces, the one it adds.

    Any control may hold a `Varying` in place of its value. Shared materials form once.
    """

    stage: Stage
    controls: msgspec.Struct
    before: Self | None = None
    second: Self | None = None

    @property
    def order(self) -> tuple[Self, ...]:
        """Every material this one is formed from, each once and after those it reads, itself last."""
        return tuple(dict.fromkeys((*(held for below in (self.before, self.second) if below is not None for held in below.order), self)))


class Domain(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """The surface a bake covers in `(rows, columns)`, a plane of `texel` meters per texel or `positions` in meters with coverage in the fourth lane.

    `origin` and the quaternion `turn` place it in the material, x, y, z, then w. `charts` number the
    chart of each texel. `across` and `down` name what lies past the edges. A `periodic` edge
    repeats, and `overlap` meters let a tile be cut and blended over `feather` meters where a stage does not repeat by itself.
    """

    shape: tuple[int, int]
    texel: float = 0.0
    origin: tuple[float, float, float] = (0.0, 0.0, 0.0)
    turn: tuple[float, float, float, float] = (0.0, 0.0, 0.0, 1.0)
    positions: Plane | None = None
    charts: NDArray[numpy.uint32] | None = None
    across: str = "clamp"
    down: str = "clamp"
    overlap: float = 0.0
    feather: float = 0.0


class Environment(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What surrounds the surface, each plane measured from the finished relief where a radius asks for it, and `weathering` rates by native name."""

    sky: Plane | None = None
    curvature: Plane | None = None
    ground: Plane | None = None
    runoff: Plane | None = None
    regions: NDArray[numpy.uint32] | None = None
    hardness: Plane | None = None
    supply: Plane | None = None
    weathering: Mapping[str, float | tuple[float, ...]] | None = None
    weathering_steps: int = 0
    sky_radius: float = 0.0
    curvature_radius: float = 0.0
    sky_slices: int = 8
    sky_steps: int = 8


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Domain", "Environment", "Material"]
