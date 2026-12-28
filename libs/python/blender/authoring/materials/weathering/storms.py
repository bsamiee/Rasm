"""Rain and what a gutter lets fall, over a mesh at one moment or as time plays, and the water, damp and salt a material shows of it."""

from typing import Annotated, Final, override

import bpy
import msgspec

from rasm.materials.forming.fields import Amount, Length, profile, ruggedness, Share
from rasm.materials.forming.processes import Coating, number, Process, SurfaceState
from rasm.materials.weathering.transport import Exposed, Flow, Packet, Pores, prefixed, Seconds, Solute, transport, Wetting
from rasm.nodes.expressions.conditions import compare, switch
from rasm.nodes.expressions.textures import WhiteNoise
from rasm.nodes.expressions.values import clamp, combine_transform, combine_xyz, Expr, Input, math, mix, positive, vector_math
from rasm.nodes.expressions.zones import repeat_zone, simulation_zone
from rasm.nodes.geometry.fields import capture_attribute, INDEX, named_attribute, object_geometry, POSITION, raycast, sample_at_nearest, self_object_transform, transform_geometry
from rasm.nodes.groups.definitions import node_group
from rasm.nodes.interfaces.sockets import Fixed

# --- [VALUES] ---------------------------------------------------------------------------

_ARRIVING: Final = "arriving"
_FACE: Final = "storm_face"
_FALL: Final = "storm_fall"

# --- [TYPES] ----------------------------------------------------------------------------


class Salt(Coating, frozen=True, kw_only=True):
    """Crystals water leaves where it dries."""

    loading: Annotated[Amount, msgspec.Meta(description="Salt on every place, beside what a storm left", extra={"unit": "kg/m2", "usual": (0.0, 0.5)})] = 0.0
    density: Annotated[Input[float], msgspec.Meta(ge=1.0, description="Density of the crust with its air", extra={"unit": "kg/m3"})] = 900.0
    crystal: Annotated[Length, msgspec.Meta(description="Size of a crystal", extra={"usual": (0.0002, 0.003)})] = 0.0009
    gathering: Annotated[Share, msgspec.Meta(description="How far crystals stand apart instead of forming a film")] = 0.7


class Water(Process, frozen=True, kw_only=True):
    """Wets a surface: water in its pores, a film on its face, and salt where it dried.

    `attribute` names the storm on the mesh to read, empty for none. Each control adds to it.
    """

    film: Annotated[Length, msgspec.Meta(description="Depth of water on the face", extra={"usual": (0.0, 0.001)})] = 0.0
    moisture: Annotated[Share, msgspec.Meta(description="Share of the pores that hold water")] = 0.0
    pooling: Annotated[Share, msgspec.Meta(description="How far a film leaves crests for the hollows beside them")] = 0.6
    strength: Annotated[Amount, msgspec.Meta(description="Factor on what the storm left, 1 as it was simulated")] = 1.0
    salt: Salt = Salt(color=(0.80, 0.78, 0.73, 1.0), roughness=0.95, hiding=0.00004)
    attribute: Annotated[str, Fixed] = ""

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Adds what the storm left on the mesh, whose depth the mesh takes and relief finer than the mesh parts, salt lying in crystals where there is little and as a crust where there is more."""
        salt, strength = self.salt, self.strength
        left = Exposed.shaded(self.attribute) if self.attribute else Exposed.read(lambda _, kind: combine_xyz() if kind is bpy.types.NodeSocketVector else number(0.0))
        film, loading = left.film * strength + self.film, (left.residue + left.pore_solute + left.dissolved) * strength + salt.loading
        grown = positive(ruggedness(held.site, salt.crystal, 0.5, seed=seed, octaves=2.0) + 0.4) * 1.45
        crust = salt.layer(loading / salt.density * mix(salt.gathering, 1.0, grown))
        salted = held.laid(crust, salt.crystal, deviation=salt.crystal * 0.02)
        lower = profile(held.hollow / math("MAXIMUM", film, 0.0002), (-1.0, 1.0)) * 2.0
        moisture = clamp(held.moisture + clamp(left.absorbed) * strength + self.moisture)
        return msgspec.structs.replace(salted, water=held.water + film * mix(self.pooling, 1.0, lower), carried=salted.carried + film, moisture=moisture, deposit=held.deposit + loading)


class Source(msgspec.Struct, frozen=True, kw_only=True):
    """Gutter, sill, spout, wire or nail that lets water go beside the rain. What misses this mesh, or lands on a shelter, is gone.

    Every part of it lets go alike: its faces, the edges and curves no face joins, each by its length,
    and its lone vertices.
    """

    origin: Annotated[Input, bpy.types.NodeSocketObject, msgspec.Meta(description="Mesh, edges, points or curve the water leaves. Its faces also keep the rain off")] = None
    mask: Annotated[Input, bpy.types.NodeSocketString, msgspec.Meta(description="Attribute of it that says where it leaks, empty for all of it")] = ""
    rate: Annotated[Amount, msgspec.Meta(description="Water all of it lets go", extra={"unit": "m3/s", "usual": (0.0, 0.0001)})] = 0.0
    concentration: Annotated[Amount, msgspec.Meta(description="Salt or metal that water carries", extra={"unit": "kg/m3"})] = 0.0
    storm: Annotated[
        Input, bpy.types.NodeSocketString, msgspec.Meta(description="Name of a storm on it, whose water comes over as, when and as fast as it runs off, in place of Mask, Rate and Concentration")
    ] = ""
    velocity: Annotated[
        Input, bpy.types.NodeSocketVector, msgspec.Meta(description="Way and speed it leaves with, beside the speed a storm gave it, in the world. 0 lets it drip", extra={"unit": "m/s"})
    ] = (0.0, 0.0, 0.0)
    spread: Annotated[
        Length, msgspec.Meta(description="Distance to this mesh a drip still runs onto, and below its faces over which one does. 0 lets every drop fall clear", extra={"usual": (0.02, 2.0)})
    ] = 0.3


class Fall(msgspec.Struct, frozen=True, kw_only=True):
    """Drops with the place each came to, the face there counted from 1, and the seconds it took. The face is 0 in the air and -1 where something else caught it."""

    drops: Expr
    place: Annotated[Expr, bpy.types.NodeSocketVector]
    face: Annotated[Expr, bpy.types.NodeSocketInt]
    time: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------


@node_group(
    bpy.types.GeometryNodeTree, members={"is_modifier": True, "description": "Rain and what a gutter lets fall run over the mesh, soak in and leave salt where they dry", "color_tag": "GEOMETRY"}
)
def storm(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    /,
    *,
    rain: Annotated[Length, msgspec.Meta(description="Depth of rain that falls on open level ground", extra={"usual": (0.001, 0.08)})] = 0.012,
    duration: Annotated[Seconds, msgspec.Meta(description="Time it falls over, after which the mesh dries")] = 1800.0,
    moment: Annotated[Seconds, msgspec.Meta(description="Time since the first drop at which the mesh is shown, read where Pace is 0")] = 1800.0,
    pace: Annotated[
        Amount, msgspec.Meta(description="Seconds of weather in each second of animation, played from Frame Start on. 0 shows one moment, whatever the frame", extra={"usual": (0.0, 1000.0)})
    ] = 0.0,
    frame_start: Annotated[int | Expr, bpy.types.NodeSocketInt, msgspec.Meta(description="Frame the first drop falls at, read where Pace is above 0. A render can begin at any later one")] = 1,
    wind: Annotated[Input, bpy.types.NodeSocketVector, msgspec.Meta(description="Meters water drifts sideways for each meter it falls, in the world")] = (0.0, 0.0, 0.0),
    gusts: Annotated[Share, msgspec.Meta(description="Share of it gusts throw against upright faces")] = 0.25,
    evaporation: Annotated[Amount, msgspec.Meta(description="Depth a wet face loses in a second", extra={"unit": "m/s"})] = 6.0e-8,
    step: Annotated[Seconds, msgspec.Meta(description="Longest step of the simulation, in which water crosses one face at most. Shorter follows fast water", extra={"usual": (0.1, 30.0)})] = 10.0,
    shelter: Annotated[Input, bpy.types.NodeSocketObject, msgspec.Meta(description="Roof, sill or neighbor that keeps water off")] = None,
    reach: Annotated[Length, msgspec.Meta(description="Farthest shelter or source that counts")] = 10.0,
    attribute: Annotated[Input, bpy.types.NodeSocketString, msgspec.Meta(description="Name the Water process of a material reads the storm by")] = "water",
    guides: Annotated[
        Input, bpy.types.NodeSocketObject, msgspec.Meta(description="Curves drawn down the mesh. Water that lands near the head of one runs into it, and water beside it follows it")
    ] = None,
    hold: Annotated[Length, msgspec.Meta(description="Distance from a curve at which it takes hold of the water", extra={"usual": (0.005, 0.2)})] = 0.04,
    source: Source = Source(),
    flow: Flow = Flow(),
    wetting: Wetting = Wetting(),
    pores: Pores = Pores(),
    solute: Solute = Solute(),
) -> Expr:
    """Rains on a mesh and dries it, water and salt conserved.

    Water runs between faces, so give the mesh faces about as wide as a stream. The Water process of a
    material shows film, damp and salt, and a bake of that material keeps them as maps. Two storms under
    names of their own leave two kinds of salt, as the lime of a wall and the copper of its gutter.

    Returns:
        The mesh, with an `Exposed` record under the attribute on its points and a `Budget` on its faces.
    """
    area, scale, unmoved = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area"), positive(flow.meters_per_unit), combine_transform()
    normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=bpy.types.NodeSocketVector)
    toward, playing, clock = vector_math("SUBTRACT", (0.0, 0.0, 1.0), wind), positive(pace) > 0.0, Expr.of(bpy.types.GeometryNodeInputSceneTime, socket="Frame")
    donor, roof, curves = (object_geometry(item, unmoved) for item in (source.origin, shelter, guides))

    world = transform_geometry(geometry, self_object_transform())
    above = raycast(Expr.of(bpy.types.GeometryNodeJoinGeometry, (world, roof, donor)), POSITION + normal * (0.001 / scale), vector_math("SCALE", vector_math("NORMALIZE", toward), reach))
    open_face = positive(vector_math("DOT_PRODUCT", normal, toward)) + (1.0 - abs(normal["Z"])) * gusts
    world, falling = capture_attribute(world, "FACE", {"Rain": open_face * ~above})
    numbered = Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, world, None, _FACE, Expr.of(bpy.types.FunctionNodeIntegerMath, INDEX, 1, operation="ADD"), domain="FACE")

    relayed, sent = compare("NOT_EQUAL", source.storm, ""), Packet.under(prefixed(source.storm, "packet"))
    spacing = 0.5 * math("SQRT", Expr.of(bpy.types.GeometryNodeAttributeStatistic, world, None, area, socket="Mean", domain="FACE"))
    shed = Expr.of(bpy.types.GeometryNodeSeparateComponents, donor, socket="Point Cloud", socket_type=bpy.types.NodeSocketGeometry)
    drops = switch(relayed, _let_go(donor, spacing, source.spread), Expr.of(bpy.types.GeometryNodeSeparateGeometry, shed, sent.water > 0.0))
    leaking = named_attribute(source.mask, default=1.0)
    given = leaking / Expr.of(bpy.types.GeometryNodeAttributeStatistic, drops, None, leaking, socket="Sum", domain="POINT")
    fall, part = _taken_in(_fallen(drops, sent.launch + source.velocity, source.spread, toward, reach, vector_math("LENGTH", flow.gravity) / scale, numbered, roof, scale), curves, hold, numbered)
    led = msgspec.structs.replace(flow, gravity=_guided(flow.gravity, curves, hold))

    def weathered(earlier: Expr | None, begin: Input[float], passing: Expr, /) -> Expr:
        """Lets the weather of one interval pass, wet while it rains and dry after, what falls late in it still landing before its end."""
        water, lasting = switch(relayed, source.rate * passing * given, sent.water), switch(relayed, passing, sent.duration)
        landed = math("MINIMUM", sent.start + fall.time, math("MAXIMUM", sent.start, begin + passing - lasting))
        packet = Packet(water=water * part, salt=switch(relayed, water * source.concentration, sent.salt) * part, start=switch(relayed, begin, landed), duration=lasting, face=fall.face)
        return transport(
            geometry,
            Expr.of(bpy.types.GeometryNodeSampleIndex, world, falling["Rain"], INDEX, domain="FACE") * (rain * scale / duration),
            arrivals=packet.published(fall.drops, _ARRIVING, "POINT"),
            arriving=_ARRIVING,
            earlier=earlier,
            attribute=attribute,
            begin=begin,
            time=passing,
            rain_time=positive(duration - begin),
            wet_time=switch(relayed | (positive(source.rate) > 0.0), positive(duration - begin), passing),
            step=step,
            evaporation=evaporation,
            flow=led,
            wetting=wetting,
            pores=pores,
            solute=solute,
        )

    begun = switch(playing, moment, positive(clock - frame_start) * clock.at("Seconds") / clock * pace)
    opened = weathered(None, 0.0, begun)

    def advanced(elapsed: Expr, held: dict[str, Expr], /) -> dict[str, Expr]:
        """Goes on from the last frame, however many lie between, and keeps what the storm opened with where no time has passed."""
        passing = elapsed * math("MAXIMUM", clock - held["frame"], 1.0) * pace
        return {"geometry": switch(passing > 0.0, held["geometry"], weathered(held["geometry"], held["time"], passing)), "time": held["time"] + passing, "frame": clock}

    played = simulation_zone({"geometry": opened, "time": begun, "frame": clock}, advanced)["geometry"]
    return Exposed.under(attribute).published(switch(playing, opened, played), attribute, "POINT")


# --- [DROPS]


def _let_go(donor: Expr, spacing: Expr, spread: Input[float], /) -> Expr:
    """Places drops over the faces of a source, along its edges and curves and at its lone vertices, a spacing apart, those of a face to run on somewhere below it."""
    points, area = bpy.types.NodeSocketGeometry, Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area")
    density = math("MAXIMUM", 1.0 / (spacing * spacing), 64.0 / Expr.of(bpy.types.GeometryNodeAttributeStatistic, donor, None, area, socket="Sum", domain="FACE"))
    over = Expr(kind=bpy.types.GeometryNodeDistributePointsOnFaces, inputs=(("Mesh", donor), ("Density", density)), socket="Points", socket_type=points)
    below = Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, over, None, _FALL, WhiteNoise().node(combine_xyz(INDEX + 0.5)) * spread, domain="POINT")
    loose = Expr.of(bpy.types.GeometryNodeInputMeshEdgeNeighbors, socket="Face Count", socket_type=bpy.types.NodeSocketInt) < 1
    lone = Expr.of(bpy.types.GeometryNodeInputMeshVertexNeighbors, socket="Vertex Count", socket_type=bpy.types.NodeSocketInt) < 1
    lines = Expr.of(
        bpy.types.GeometryNodeJoinGeometry, (Expr.of(bpy.types.GeometryNodeMeshToCurve, donor, loose), Expr.of(bpy.types.GeometryNodeSeparateComponents, donor, socket="Curve", socket_type=points))
    )
    along = Expr(kind=bpy.types.GeometryNodeCurveToPoints, members={"mode": "LENGTH"}, inputs=(("Curve", lines), ("Length", spacing)), socket="Points", socket_type=points)
    return Expr.of(bpy.types.GeometryNodeJoinGeometry, (below, along, Expr.of(bpy.types.GeometryNodeMeshToPoints, donor, lone, None, 0.0, mode="VERTICES")))


def _fallen(drops: Expr, velocity: Expr, spread: Input[float], toward: Expr, reach: Input[float], pull: Expr, numbered: Expr, roof: Expr, scale: Expr, /) -> Fall:
    """Lets drips run onto the nearest face in reach, and every other drop fly at a velocity of its own until something catches it."""
    face, drop, down = named_attribute(_FACE, bpy.types.NodeSocketInt), named_attribute(_FALL), toward * -1.0
    ways, below, thrown = Expr.of(bpy.types.GeometryNodeJoinGeometry, (numbered, roof)), vector_math("SCALE", down, drop), vector_math("LENGTH", velocity) > 0.0
    place = POSITION + below
    nearest = Expr.of(bpy.types.GeometryNodeProximity, numbered, None, place, target_element="FACES")
    clear = ~(raycast(ways, POSITION, below) | raycast(roof, place, nearest - place))
    drips = (thrown < 0.5) * clear * (nearest.at("Distance", bpy.types.NodeSocketFloat) < spread)
    start = {"place": nearest, "face": switch(drips > 0.0, 0, Expr.of(bpy.types.GeometryNodeSampleNearestSurface, numbered, face, None, place)), "time": math("SQRT", 2.0 * drop / pull) * drips}
    segments = switch(Expr.of(bpy.types.GeometryNodeAttributeStatistic, drops, None, thrown, socket="Max", domain="POINT"), 1, 16)
    drops, held = capture_attribute(drops, "POINT", start)

    launch = velocity / scale
    flight = (launch["Z"] + math("SQRT", launch["Z"] ** 2.0 + 2.0 * pull * reach)) / pull

    def flown(seconds: Expr, /) -> Expr:
        return POSITION + vector_math("SCALE", launch, seconds) + vector_math("SCALE", down, 0.5 * pull * seconds * seconds)

    def cast(step: Expr, held: Fall, /) -> Fall:
        begin, end = flight * step / segments, flight * (step + 1.0) / segments
        way = flown(end) - flown(begin)
        hit = raycast(ways, flown(begin), way, face)
        caught, struck = hit & compare("EQUAL", held.face, 0), hit.at("Attribute", bpy.types.NodeSocketInt)
        state = {
            "place": switch(caught, held.place, hit.at("Hit Position", bpy.types.NodeSocketVector)),
            "face": switch(caught, held.face, switch(compare("GREATER_THAN", struck, 0), -1, struck)),
            "time": switch(caught, held.time, begin + (end - begin) * hit.at("Hit Distance", bpy.types.NodeSocketFloat) / vector_math("LENGTH", way)),
        }
        points, state = capture_attribute(held.drops, "POINT", state)
        return Fall(drops=points, **state)

    end = repeat_zone(segments, Fall(drops=drops, **held), cast)
    return msgspec.structs.replace(end, drops=Expr.of(bpy.types.GeometryNodeSeparateGeometry, end.drops, compare("GREATER_THAN", end.face, 0)))


def _taken_in(fall: Fall, curves: Expr, hold: Expr, numbered: Expr, /) -> tuple[Fall, Expr]:
    """Divides each drop among the curves whose heads it landed in reach of, the nearer taking more, and returns the share each copy of it has."""
    integer = bpy.types.NodeSocketInt
    drops, state = capture_attribute(fall.drops, "POINT", {"place": fall.place, "face": fall.face, "time": fall.time, "drop": INDEX})
    count = Expr.of(bpy.types.GeometryNodeAttributeDomainSize, curves, socket="Spline Count", socket_type=integer, component="CURVE")
    copies = Expr.of(bpy.types.GeometryNodeDuplicateElements, drops, None, Expr.of(bpy.types.FunctionNodeIntegerMath, count, 1, operation="ADD"), domain="POINT")
    copy = copies.at("Duplicate Index", integer)
    head = Expr(kind=bpy.types.GeometryNodeSampleCurve, inputs=(("Curves", curves), ("Curve Index", copy - 1.0)), socket="Position", socket_type=bpy.types.NodeSocketVector)
    guided = compare("GREATER_THAN", copy, 0)
    pull = guided * clamp(1.0 - vector_math("DISTANCE", state["place"], head) / hold)
    total = Expr.of(bpy.types.GeometryNodeAccumulateField, pull, state["drop"], socket="Total", domain="POINT")
    face = Expr.of(bpy.types.GeometryNodeSampleNearestSurface, numbered, named_attribute(_FACE, integer), None, head)
    part = switch(guided, 1.0 - (total > 0.0), pull / total)
    return Fall(drops=copies, place=state["place"], face=switch(guided, state["face"], face), time=state["time"]), part


def _guided(gravity: Input, curves: Expr, width: Expr, /) -> Expr:
    """Turns gravity along the nearest of drawn curves, within a width of it."""
    place = self_object_transform() @ POSITION
    points = Expr(kind=bpy.types.GeometryNodeCurveToPoints, members={"mode": "LENGTH"}, inputs=(("Curve", curves), ("Length", width * 0.5)), socket="Points", socket_type=bpy.types.NodeSocketGeometry)
    nearest = Expr.of(bpy.types.GeometryNodeProximity, points, None, place, target_element="POINTS")
    along = vector_math("NORMALIZE", sample_at_nearest(points, points.at("Tangent", bpy.types.NodeSocketVector), place))
    held = nearest.at("Is Valid", bpy.types.NodeSocketBool) * clamp(2.0 - nearest.at("Distance", bpy.types.NodeSocketFloat) * 2.0 / width)
    return mix(held, gravity, vector_math("SCALE", along, vector_math("LENGTH", gravity)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Source", "Water", "storm"]
