"""What settles on a surface, grows over it, runs down it and wears it away as years pass."""

from typing import Annotated, override

import msgspec

from rasm.materials.forming.fields import Amount, draws, fading, Fronts, Length, profile, Relief, Share, Variation, Years
from rasm.materials.forming.processes import Coating, Crust, Process, SurfaceState
from rasm.nodes.expressions.textures import AmbientOcclusion, WhiteNoise
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, mix, positive, vector_math

# --- [TYPES] ----------------------------------------------------------------------------

type Pull = Annotated[Input[float], msgspec.Meta(ge=-8.0, le=8.0)]


class Preference(msgspec.Struct, frozen=True, kw_only=True):
    """Where growth runs fastest, each the logarithm of the rate gained and negative where it is avoided."""

    edge: Annotated[Pull, msgspec.Meta(description="Pull of the border of a piece")] = 0.0
    pit: Annotated[Pull, msgspec.Meta(description="Pull of hollows")] = 1.0
    up: Annotated[Pull, msgspec.Meta(description="Pull of faces that look up")] = 0.0
    moisture: Annotated[Pull, msgspec.Meta(description="Pull of soaked places")] = 2.0
    reach: Annotated[Length, msgspec.Meta(description="Distance from which a border or a hollow is felt", extra={"usual": (0.0005, 0.05)})] = 0.006
    places: Annotated[Variation, msgspec.Meta(description="Change of the rate between rich and poor places")] = Variation(amount=0.6, wavelength=0.5, raggedness=0.55)

    def rate(self, held: SurfaceState, seed: Expr, /) -> Expr:
        """Factor by which a place grows faster than an open, dry, level one."""
        drawn = held.arris(self.reach) * self.edge + held.sunk(self.reach) * self.pit + held.moisture * self.moisture + held.facing["Z"] * self.up
        return math("EXPONENT", drawn + self.places.at(held.site, seed))


class Growth(Process, frozen=True, kw_only=True):
    """Grows a crust from strewn places outward for years: lichen, moss, lime, salt, rust or patina."""

    film: Crust = Crust(color=(0.46, 0.49, 0.36, 1.0), aged=(0.30, 0.31, 0.27, 1.0), roughness=0.92, turning=15.0)
    age: Annotated[Years, msgspec.Meta(description="Time since the surface was clean")] = 30.0
    fronts: Fronts = Fronts()
    building: Annotated[Years, msgspec.Meta(description="Time in which a place builds up behind the front")] = 5.0
    thickness: Annotated[Length, msgspec.Meta(description="Thickness it settles at", extra={"usual": (0.00001, 0.01)})] = 0.0004
    rim: Annotated[Amount, msgspec.Meta(description="Extra thickness along the front, over the thickness")] = 0.4
    width: Annotated[Length, msgspec.Meta(description="Width of that rim")] = 0.002
    crumble: Annotated[Variation, msgspec.Meta(description="Thickness from crumb to crumb of its skin")] = Variation(amount=0.5, wavelength=0.0012, raggedness=0.55)
    preference: Preference = Preference()

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Finds how long ago the front passed each place, which decides thickness, color and rim together."""
        since = self.fronts.since(held.site, held.years(self.age), self.preference.rate(held, seed + 60.0), seed)
        front = fading(since * self.fronts.speed, self.width) * self.rim
        built = (1.0 - fading(since, self.building)) * (1.0 + self.crumble.at(held.site, seed + 61.0, octaves=3.0))
        thick = positive(built + front) * self.thickness * (since > 0.0)
        return held.laid(self.film.aged_layer(thick, since), self.crumble.wavelength, deviation=self.thickness * 0.3)


class Erosion(Process, frozen=True, kw_only=True):
    """Washes films off and wears soft matter back faster than hard, most at an arris and least in a hollow."""

    depth: Annotated[Length, msgspec.Meta(description="Depth the softest open face loses in a century", extra={"usual": (0.0, 0.04)})] = 0.008
    age: Annotated[Years, msgspec.Meta(description="Time in the open")] = 50.0
    exposure: Annotated[Share, msgspec.Meta(description="Share of the rain that arrives. Link a baked Rain of Surroundings to shelter a wall")] = 1.0
    arris: Annotated[Share, msgspec.Meta(description="Extra loss along an edge")] = 0.6
    reach: Annotated[Length, msgspec.Meta(description="Distance over which an edge or a hollow is felt", extra={"usual": (0.001, 0.02)})] = 0.005
    unevenness: Annotated[Variation, msgspec.Meta(description="Change of the loss")] = Variation(amount=0.35)

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Takes depth by hardness, so mortar recedes behind brick and a skin holds until it is breached."""
        soft, chance = positive(1.0 - held.hardness) ** 3.0, positive(1.0 + self.unevenness.at(held.stock, seed))
        open_face = (held.arris(self.reach) * self.arris + 1.0) * fading(held.hollow, self.reach)
        lost = soft * chance * open_face * (held.years(self.age) / 100.0) * self.depth * self.exposure
        return held.carved(lost, self.unevenness.wavelength, deviation=self.depth * 0.05)


class Leaks(Process, frozen=True, kw_only=True):
    """Draws runs down the face below the places water comes from, each fading, spreading and drying at its edge."""

    film: Annotated[Coating, msgspec.Meta(description="What the water leaves")] = Coating(color=(0.11, 0.095, 0.08, 1.0), roughness=0.8, hiding=0.00002)
    share: Annotated[Share, msgspec.Meta(description="Share of places a run starts from. Link a sill, a joint or a painted attribute")] = 0.35
    drop: Annotated[Length, msgspec.Meta(description="Distance below a gutter or a sill, whose runs start there. Link Eave Height of Surroundings, 0 strews them over the face")] = 0.0
    spacing: Annotated[Length, msgspec.Meta(description="Distance between runs", extra={"usual": (0.01, 0.5)})] = 0.05
    length: Annotated[Length, msgspec.Meta(description="Distance a run fades over", extra={"usual": (0.02, 1.0)})] = 0.35
    width: Annotated[Length, msgspec.Meta(description="Half width of a run at its source", extra={"usual": (0.001, 0.02)})] = 0.006
    spreading: Annotated[Share, msgspec.Meta(description="Half width a run gains over the distance it fell", extra={"usual": (0.0, 0.05)})] = 0.02
    stray: Annotated[Relief, msgspec.Meta(description="Distance a run wanders aside")] = Relief(height=0.006, wavelength=0.17, raggedness=0.5)
    rim: Annotated[Share, msgspec.Meta(description="How much more of it dries along the edges of a run than in the middle")] = 0.55
    thickness: Annotated[Length, msgspec.Meta(description="Thickness left at the source of a full run", extra={"usual": (0.000001, 0.0005)})] = 0.00003
    age: Annotated[Years, msgspec.Meta(description="Time the places have been open")] = 20.0
    filling: Annotated[Years, msgspec.Meta(description="Time in which a run builds up")] = 10.0

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Follows gravity across the face, whichever way the face was turned."""
        steep = vector_math("LENGTH", combine_xyz(held.facing["X"], held.facing["Y"]))
        down = combine_xyz(held.facing["X"], held.facing["Y"]) / steep
        fallen, across = vector_math("DOT_PRODUCT", held.site, down), held.site["Y"] * down["X"] - held.site["X"] * down["Y"]
        wandered = across + self.stray.at(combine_xyz(across * 0.3, fallen), seed, octaves=3.0)
        lane = math("FLOOR", wandered / self.spacing)
        reach = self.length * 2.5
        lifted = fallen / reach + WhiteNoise().node(combine_xyz(lane, seed))
        eave = math("GREATER_THAN", self.drop, 0.0)
        cell = math("FLOOR", lifted) * (1.0 - eave)

        def run(back: float, /) -> Expr:
            marks, chance = (draws(combine_xyz(lane, cell - back), seed + stream) for stream in (0.0, 1.0))
            below = mix(eave, (lifted - (cell - back) - marks["Green"]) * reach, self.drop)
            half = math("MAXIMUM", below * self.spreading + mix(marks["Blue"], 0.4, 1.0) * self.width, 1e-6)
            aside = (wandered / self.spacing - lane - mix(marks["Red"], 0.3, 0.7)) * self.spacing / half
            section = positive(1.0 - aside**4.0) * mix(self.rim, 1.0, aside * aside)
            started = (chance["Red"] < self.share) * profile(below, (0.0, self.width))
            return started * section * fading(below, self.length)

        load = math("MAXIMUM", run(0.0), run(1.0)) * steep * (1.0 - fading(held.years(self.age), self.filling))
        return held.coated(self.film.layer(load * self.thickness))


class Dust(Process, frozen=True, kw_only=True):
    """Lets dust, soot or sand settle on what looks up and stay in what lies deep."""

    film: Coating = Coating(color=(0.32, 0.28, 0.23, 1.0), roughness=0.95, hiding=0.00002)
    amount: Annotated[Length, msgspec.Meta(description="Thickness on an open level face", extra={"usual": (0.000005, 0.0005)})] = 0.00002
    settling: Annotated[Share, msgspec.Meta(description="Clings to every face alike at 0, lies only on what faces up at 1")] = 0.5
    gathering: Annotated[Share, msgspec.Meta(description="Extra dust a hollow or a corner keeps")] = 0.7
    reach: Annotated[Length, msgspec.Meta(description="Depth of the hollows that keep it", extra={"usual": (0.001, 0.05)})] = 0.004
    corner: Annotated[Length, msgspec.Meta(description="Distance within which other faces shelter it", extra={"usual": (0.01, 0.5)})] = 0.08
    clouds: Annotated[Variation, msgspec.Meta(description="Unevenness from place to place")] = Variation(amount=0.4, wavelength=0.25)

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Weighs how level, how deep and how sheltered each place is."""
        level = mix(self.settling, 1.0, positive(held.facing["Z"]))
        shelter = 1.0 - AmbientOcclusion(samples=8, distance=self.corner / held.meters_per_unit).node()
        kept = math("EXPONENT", (held.sunk(self.reach) * 1.5 + shelter * 3.0) * self.gathering + self.clouds.at(held.site, seed))
        load = (level + shelter * self.gathering * 0.5) * kept * self.amount
        return held.coated(self.film.layer(load))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Dust", "Erosion", "Growth", "Leaks", "Preference"]
