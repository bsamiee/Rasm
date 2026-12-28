"""What rain, frost, feet and tools take off a surface."""

from typing import Annotated, override

import msgspec

from rasm.materials.forming.fields import patches, ruggedness
from rasm.materials.forming.processes import Length, Process, Share, SurfaceState, Years
from rasm.nodes.expressions.terms import clamped, math, mixed, positive

# --- [TYPES] ----------------------------------------------------------------------------


class Erosion(Process, frozen=True, kw_only=True):
    """Washes films off and wears soft matter back faster than hard, most at an arris and least in a hollow."""

    depth: Annotated[Length, msgspec.Meta(description="Depth the softest open face loses in a century", extra={"usual": (0.0, 0.01)})] = 0.002
    age: Annotated[Years, msgspec.Meta(description="Time in the open")] = 50.0
    exposure: Annotated[Share, msgspec.Meta(description="Share of the rain that arrives. Link a baked Rain of Surroundings to shelter a wall")] = 1.0
    arris: Annotated[Share, msgspec.Meta(description="Extra loss along an edge")] = 0.6
    reach: Annotated[Length, msgspec.Meta(description="Distance over which an edge or a hollow is felt", extra={"usual": (0.001, 0.02)})] = 0.005
    unevenness: Annotated[Share, msgspec.Meta(description="Change of the loss from place to place")] = 0.35
    patch: Annotated[Length, msgspec.Meta(description="Size of those places", extra={"usual": (0.005, 0.3)})] = 0.03

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Takes depth by hardness, so mortar recedes behind brick and a skin holds until it is breached."""
        years = math("DIVIDE", math("MINIMUM", self.age, held.age), 100.0)
        soft = positive(1.0 - held.hardness) ** 3.0 * 4.0
        edged = math("EXPONENT", math("MINIMUM", held.edge_distance, 0.0) / self.reach) * self.arris + 1.0
        open_face = math("EXPONENT", positive(held.hollow) / self.reach * -1.0)
        chance = positive(1.0 + ruggedness(held.stock, self.patch, 0.6, seed=held.object + self.seed) * self.unevenness)
        return held.carved(soft * edged * open_face * chance * years * self.depth * self.exposure, self.patch, deviation=math("MULTIPLY", self.depth, 0.2))


class Abrasion(Process, frozen=True, kw_only=True):
    """Rubs a face down from its highest places: a hone, a sander, feet or hands."""

    depth: Annotated[Length, msgspec.Meta(description="Depth below the face the plane reaches", extra={"usual": (0.0, 0.01)})] = 0.0004
    pressure: Annotated[Share, msgspec.Meta(description="How far hard matter is cut to the same plane as soft, 1 for a machine")] = 0.7
    polish: Annotated[Share, msgspec.Meta(description="Share of the roughness it takes where it touched")] = 0.4
    share: Annotated[Share, msgspec.Meta(description="Share of the area it reached. Link a painted path here")] = 1.0
    patch: Annotated[Length, msgspec.Meta(description="Size of the places it reached", extra={"usual": (0.05, 2.0)})] = 0.3

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Cuts only what stands above the plane, so layers survive in hollows and part on crests."""
        reached = patches(ruggedness(held.site, self.patch, 0.55, seed=held.object + self.seed), self.share, 0.6)
        yielding = mixed(self.pressure, positive(1.0 - held.hardness), 1.0)
        touched = positive(yielding * self.depth - held.hollow) * reached
        return held.carved(touched, self.patch).polished(clamped(touched * 20000.0) * self.polish)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Abrasion", "Erosion"]
