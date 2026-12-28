"""What settles on a surface, grows over it, runs down it and wears it away as years pass."""

from typing import Annotated, override

import msgspec

from rasm.materials.forming.fields import draws, profile, ruggedness, spread_since
from rasm.materials.forming.processes import Amount, Layer, Length, number, Process, Share, Substance, SurfaceState, Years
from rasm.materials.surfaces.inputs import Color
from rasm.nodes.expressions.textures import AmbientOcclusion, WhiteNoise
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, mix, positive, vector_math

# --- [TYPES] ----------------------------------------------------------------------------

type Pull = Annotated[Input[float], msgspec.Meta(ge=-8.0, le=8.0)]


class Preference(msgspec.Struct, frozen=True, kw_only=True):
    """Where growth runs fastest, each the logarithm of the rate gained and negative where it is avoided."""

    edge: Annotated[Pull, msgspec.Meta(description="Pull of the border of a piece")] = 0.0
    pit: Annotated[Pull, msgspec.Meta(description="Pull of hollows")] = 1.0
    up: Annotated[Pull, msgspec.Meta(description="Pull of faces that look up")] = 0.0
    moisture: Annotated[Pull, msgspec.Meta(description="Pull of soaked places")] = 2.0
    reach: Annotated[Length, msgspec.Meta(description="Distance from which a border or a hollow is felt", extra={"usual": (0.0005, 0.05)})] = 0.006
    clustering: Annotated[Share, msgspec.Meta(description="Deviation of the rate between rich and poor places")] = 0.6
    cluster: Annotated[Length, msgspec.Meta(description="Distance between rich places", extra={"usual": (0.02, 2.0)})] = 0.5

    def rate(self, held: SurfaceState, seed: Expr, /) -> Expr:
        """Factor by which a place grows faster than an open, dry, level one."""
        border = math("EXPONENT", math("MINIMUM", held.edge_distance, 0.0) / self.reach) * self.edge
        sunk = clamp(held.hollow / self.reach, -1.0, 1.0) * self.pit
        damp = held.moisture * self.moisture + held.facing["Z"] * self.up
        return math("EXPONENT", border + sunk + damp + ruggedness(held.site, self.cluster, 0.55, seed=seed) * self.clustering)


class Growth(Process, frozen=True, kw_only=True):
    """Grows a crust from strewn places outward for years: lichen, moss, lime, salt, rust or patina."""

    fresh: Annotated[Color, msgspec.Meta(description="Color of the layer as it forms")] = (0.46, 0.49, 0.36, 1.0)
    aged: Annotated[Color, msgspec.Meta(description="Color it turns to")] = (0.30, 0.31, 0.27, 1.0)
    roughness: Share = 0.92
    turning: Annotated[Years, msgspec.Meta(description="Time in which it ages")] = 15.0
    age: Annotated[Years, msgspec.Meta(description="Time since the surface was clean")] = 30.0
    delay: Annotated[Years, msgspec.Meta(description="Mean wait before a place starts")] = 8.0
    speed: Annotated[Length, msgspec.Meta(description="Distance a front covers in a year", extra={"usual": (0.0002, 0.02)})] = 0.0012
    spacing: Annotated[Length, msgspec.Meta(description="Distance between the first places", extra={"usual": (0.01, 0.5)})] = 0.12
    variety: Annotated[Share, msgspec.Meta(description="Doublings and halvings of the speed between places")] = 1.0
    raggedness: Annotated[Share, msgspec.Meta(description="Departure of a front from a smooth outline")] = 0.6
    building: Annotated[Years, msgspec.Meta(description="Time in which a place builds up behind the front")] = 5.0
    thickness: Annotated[Length, msgspec.Meta(description="Thickness it settles at", extra={"usual": (0.00001, 0.01)})] = 0.0004
    hiding: Annotated[Length, msgspec.Meta(description="Thickness that hides what lies beneath")] = 0.0001
    rim: Annotated[Amount, msgspec.Meta(description="Extra thickness along the front, over the thickness")] = 0.4
    width: Annotated[Length, msgspec.Meta(description="Width of that rim")] = 0.002
    grain: Annotated[Length, msgspec.Meta(description="Size of the crumbs on its skin", extra={"usual": (0.0002, 0.005)})] = 0.0012
    crumble: Annotated[Share, msgspec.Meta(description="Unevenness of that skin over its thickness")] = 0.5
    preference: Preference = Preference()

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Finds how long ago the front passed each place, which decides thickness, color and rim together."""
        seed = held.object + self.seed
        years = math("MINIMUM", self.age, held.age)
        since = spread_since(
            held.site, years, spacing=self.spacing, speed=self.preference.rate(held, seed + 60.0) * self.speed, delay=self.delay, variety=self.variety, raggedness=self.raggedness, seed=seed
        )
        behind = positive(since)
        front = math("EXPONENT", behind * -1.0 * self.speed / self.width) * self.rim * (since > 0.0)
        built = 1.0 - math("EXPONENT", behind * -1.0 / self.building)
        crumbs = ruggedness(held.site, self.grain, 0.55, seed=seed + 61.0, octaves=3.0) * self.crumble
        thick = positive(built * (1.0 + crumbs) + front) * self.thickness * (since > 0.0)
        color = mix(1.0 - math("EXPONENT", behind * -1.0 / self.turning), self.fresh, self.aged)
        return held.laid(Layer(substance=Substance.of(color, self.roughness), thickness=thick, hiding=number(self.hiding)), self.grain, deviation=math("MULTIPLY", self.thickness, 0.3))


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


class Leaks(Process, frozen=True, kw_only=True):
    """Draws runs down the face below the places water comes from, each fading, spreading and drying at its edge."""

    color: Annotated[Color, msgspec.Meta(description="Color of what the water leaves")] = (0.11, 0.095, 0.08, 1.0)
    roughness: Share = 0.8
    share: Annotated[Share, msgspec.Meta(description="Share of places a run starts from. Link a sill, a joint or a painted attribute")] = 0.35
    spacing: Annotated[Length, msgspec.Meta(description="Distance between runs", extra={"usual": (0.01, 0.5)})] = 0.05
    length: Annotated[Length, msgspec.Meta(description="Distance a run fades over", extra={"usual": (0.02, 1.0)})] = 0.35
    width: Annotated[Length, msgspec.Meta(description="Half width of a run at its source", extra={"usual": (0.001, 0.02)})] = 0.006
    spreading: Annotated[Share, msgspec.Meta(description="Half width a run gains over the distance it fell", extra={"usual": (0.0, 0.05)})] = 0.02
    stray: Annotated[Length, msgspec.Meta(description="Distance a run wanders aside")] = 0.006
    rim: Annotated[Share, msgspec.Meta(description="How much more of it dries along the edges of a run than in the middle")] = 0.55
    thickness: Annotated[Length, msgspec.Meta(description="Thickness left at the source of a full run", extra={"usual": (0.000001, 0.0005)})] = 0.00003
    hiding: Annotated[Length, msgspec.Meta(description="Thickness that hides what lies beneath")] = 0.00002
    age: Annotated[Years, msgspec.Meta(description="Time the places have been open")] = 20.0
    filling: Annotated[Years, msgspec.Meta(description="Time in which a run builds up")] = 10.0

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Follows gravity across the face, whichever way the face was turned."""
        seed = held.object + self.seed
        steep = vector_math("LENGTH", combine_xyz(held.facing["X"], held.facing["Y"]))
        down = combine_xyz(held.facing["X"], held.facing["Y"]) / steep
        fallen, across = vector_math("DOT_PRODUCT", held.site, down), held.site["Y"] * down["X"] - held.site["X"] * down["Y"]
        wandered = across + ruggedness(combine_xyz(across * 0.3, fallen), math("MULTIPLY", self.length, 0.5), seed=seed, octaves=3.0) * self.stray
        lane = math("FLOOR", wandered / self.spacing)
        reach = math("MULTIPLY", self.length, 2.5)
        lifted = fallen / reach + WhiteNoise().node(combine_xyz(lane, seed))
        cell = math("FLOOR", lifted)

        def run(back: float, /) -> Expr:
            marks, chance = (draws(combine_xyz(lane, cell - back), seed + stream) for stream in (0.0, 1.0))
            below = (lifted - (cell - back) - marks["Green"]) * reach
            half = below * self.spreading + mix(marks["Blue"], 0.4, 1.0) * self.width
            aside = (wandered / self.spacing - lane - mix(marks["Red"], 0.3, 0.7)) * self.spacing / half
            section = positive(1.0 - aside**4.0) * mix(self.rim, 1.0, aside * aside)
            started = (chance["Red"] < self.share) * profile(below, (0.0, self.width))
            return started * section * math("EXPONENT", positive(below) / self.length * -1.0)

        built = 1.0 - math("EXPONENT", math("MULTIPLY", math("DIVIDE", math("MINIMUM", self.age, held.age), self.filling), -1.0))
        load = math("MAXIMUM", run(0.0), run(1.0)) * steep * built
        return held.coated(Layer(substance=Substance.of(self.color, self.roughness), thickness=load * self.thickness, hiding=number(self.hiding)))


class Dust(Process, frozen=True, kw_only=True):
    """Lets dust, soot or sand settle on what looks up and stay in what lies deep."""

    color: Color = (0.32, 0.28, 0.23, 1.0)
    roughness: Share = 0.95
    amount: Annotated[Length, msgspec.Meta(description="Thickness on an open level face", extra={"usual": (0.000005, 0.0005)})] = 0.00002
    settling: Annotated[Share, msgspec.Meta(description="Clings to every face alike at 0, lies only on what faces up at 1")] = 0.5
    gathering: Annotated[Share, msgspec.Meta(description="Extra dust a hollow or a corner keeps")] = 0.7
    reach: Annotated[Length, msgspec.Meta(description="Depth of the hollows that keep it", extra={"usual": (0.001, 0.05)})] = 0.004
    corner: Annotated[Length, msgspec.Meta(description="Distance within which other faces shelter it", extra={"usual": (0.01, 0.5)})] = 0.08
    clouding: Annotated[Share, msgspec.Meta(description="Unevenness from place to place")] = 0.4
    cloud: Annotated[Length, msgspec.Meta(description="Size of a dusty place")] = 0.25
    hiding: Annotated[Length, msgspec.Meta(description="Thickness that hides what lies beneath")] = 0.00002

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Weighs how level, how deep and how sheltered each place is."""
        level = mix(self.settling, 1.0, positive(held.facing["Z"]))
        shelter = 1.0 - AmbientOcclusion(samples=8, distance=math("DIVIDE", self.corner, held.meters_per_unit)).node()
        sunk = clamp(held.hollow / self.reach, -1.0, 1.0)
        kept = math("EXPONENT", (sunk * 1.5 + shelter * 3.0) * self.gathering + ruggedness(held.site, self.cloud, 0.6, seed=held.object + self.seed) * self.clouding)
        load = (level + shelter * self.gathering * 0.5) * kept * self.amount
        return held.coated(Layer(substance=Substance.of(self.color, self.roughness), thickness=load, hiding=number(self.hiding)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Dust", "Erosion", "Growth", "Leaks", "Preference"]
