"""Material graphs, the surfaces they form on and what surrounds those."""

from collections.abc import Mapping
from functools import cached_property
from typing import Self

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.textures.materials.listing import Plane, Stage

# --- [TYPES] ----------------------------------------------------------------------------


class Material(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """One stage with its controls, over the material it changes and, for a stage of two surfaces, the one it adds.

    `controls` is a record of the stage, any control of which may hold a `Varying`. A material that
    several others stand on forms once.
    """

    stage: Stage
    controls: msgspec.Struct
    before: Self | None = None
    second: Self | None = None

    @cached_property
    def order(self) -> tuple[Self, ...]:
        """Every material this one is formed from, each once and after those it stands on, itself last."""
        return tuple(dict.fromkeys((*(held for below in (self.before, self.second) if below is not None for held in below.order), self)))


class Domain(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """The surface a bake covers in `(rows, columns)`: a plane, or texels lying at `positions`.

    A plane states the meters one `texel` spans. Positions are meters, with coverage in a fourth
    lane, and `charts` number the chart of each texel. `origin` in meters and the quaternion `turn`
    (x, y, z, w) place either in the material.

    `across` and `down` name what lies past the left and right and past the top and bottom edges
    in the listing's `metal_wrap_mode_code`, `periodic` for a tile. Stages that do not repeat by
    themselves close a tile along a cut within `overlap` meters of its edge, blended over `feather` meters.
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
    """What surrounds the surface, a plane of the domain's shape for each influence.

    `sky` holds the bent normal and visibility, `curvature` the largest and smallest convexity in
    1/m, `ground` the bed, loose matter and water in meters, `runoff` the direction and amount of
    water leaving a texel, and `regions` the number of each region. `hardness` and `supply` run from
    0 to 1 and slow or feed erosion.

    Where a plane is missing, `sky_radius` and `curvature_radius` above 0 measure it on the relief
    within that many meters, the sky in `sky_slices` directions of `sky_steps` distances, and
    `weathering` erodes the ground. It states the rates of the listing's `Relief_weathering` by name,
    for water that travels `weathering_steps` texels at each scale.
    """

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
