"""Water on and in a surface, and the salt it leaves, from values or from the storm that ran over the mesh."""

from typing import Annotated, override

import msgspec
from rasm.nodes.expressions.values import clamp, Expr, Input, math, mix, positive

from rasm.materials.forming.fields import profile, ruggedness
from rasm.materials.forming.processes import Amount, Layer, Length, number, Process, Share, Substance, SurfaceState
from rasm.materials.surfaces.inputs import Color
from rasm.materials.weathering.events import Exposed
from rasm.nodes.interfaces.sockets import Fixed

# --- [TYPES] ----------------------------------------------------------------------------

type Loading = Annotated[Input[float], msgspec.Meta(ge=0.0, extra={"unit": "kg/m2"})]


class Salt(msgspec.Struct, frozen=True, kw_only=True):
    """Crystals water leaves where it dries."""

    loading: Annotated[Loading, msgspec.Meta(description="Salt on every place, beside what a storm left", extra={"usual": (0.0, 0.5)})] = 0.0
    color: Color = (0.80, 0.78, 0.73, 1.0)
    roughness: Share = 0.95
    density: Annotated[Input[float], msgspec.Meta(ge=1.0, description="Density of the crust with its air", extra={"unit": "kg/m3"})] = 900.0
    crystal: Annotated[Length, msgspec.Meta(description="Size of a crystal", extra={"usual": (0.0002, 0.003)})] = 0.0009
    gathering: Annotated[Share, msgspec.Meta(description="How far crystals stand apart instead of forming a film")] = 0.7
    hiding: Annotated[Length, msgspec.Meta(description="Thickness that hides what lies beneath")] = 0.00004


class Water(Process, frozen=True, kw_only=True):
    """Wets a surface: water in its pores, a film on its face, and salt where it dried.

    `attribute` names the storm on the mesh to read, empty for none. Each control adds to it.
    """

    film: Annotated[Length, msgspec.Meta(description="Depth of water on the face", extra={"usual": (0.0, 0.001)})] = 0.0
    moisture: Annotated[Share, msgspec.Meta(description="Share of the pores that hold water")] = 0.0
    pooling: Annotated[Share, msgspec.Meta(description="How far a film leaves crests for the hollows beside them")] = 0.6
    strength: Annotated[Amount, msgspec.Meta(description="Factor on what the storm left, 1 as it was simulated")] = 1.0
    salt: Salt = Salt()
    attribute: Annotated[str, Fixed] = ""

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Adds what the storm left on the mesh, whose depth the mesh takes and relief finer than the mesh parts."""
        storm = Exposed.shaded(self.attribute) if self.attribute else None
        ran, soaked, dried = (
            (number(0.0), number(0.0), number(0.0))
            if storm is None
            else (storm.film * self.strength, clamp(storm.absorbed) * self.strength, (storm.residue + storm.pore_solute + storm.dissolved) * self.strength)
        )
        film, loading = ran + self.film, dried + self.salt.loading
        lower = profile(held.hollow / math("MAXIMUM", film, 0.0002), (-1.0, 1.0)) * 2.0
        salted = self._salted(held, loading)
        return msgspec.structs.replace(
            salted, water=held.water + film * mix(self.pooling, 1.0, lower), carried=salted.carried + film, moisture=clamp(held.moisture + soaked + self.moisture), deposit=held.deposit + loading
        )

    def _salted(self, held: SurfaceState, loading: Expr, /) -> SurfaceState:
        """Lays the loading as separate crystals where there is little, closing into a crust where there is more."""
        salt = self.salt
        mean = loading / salt.density
        grown = positive(ruggedness(held.site, salt.crystal, 0.5, seed=held.object + self.seed, octaves=2.0) + 0.4) * 1.45
        thick = mean * mix(salt.gathering, 1.0, grown)
        crust = Layer(substance=Substance.of(salt.color, salt.roughness), thickness=thick, hiding=number(salt.hiding))
        return held.laid(crust, salt.crystal, deviation=math("MULTIPLY", salt.crystal, 0.02))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Water"]
