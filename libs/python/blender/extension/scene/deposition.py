"""Native receiver fields for directional exposure and surface runoff."""

from collections.abc import Mapping
from typing import Annotated, Literal, TYPE_CHECKING

import bpy

from ..nodes.groups import grouped
from ..nodes.matrices import inverted, transformed
from ..nodes.sampling import column, POSITION, stored, STORED_ATTRIBUTES
from ..nodes.terms import boolean_math, compare, Expr, math, mixed, repeat_zone, Scalar, switched, Term, vector

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [GEOMETRY] ------------------------------------------------------------------------------


def object_info(object_: Term, *, relative: bool = False, instance: bool = False) -> Expr:
    return Expr.of(
        bpy.types.GeometryNodeObjectInfo, object_, instance, socket="Geometry", socket_type=bpy.types.NodeSocketGeometry, members={"transform_space": "RELATIVE" if relative else "ORIGINAL"}
    )


def receiver_transform() -> Expr:
    receiver = Expr.of(bpy.types.GeometryNodeSelfObject, socket_type=bpy.types.NodeSocketObject)
    return object_info(receiver).at("Transform", bpy.types.NodeSocketMatrix)


def placed(geometry: Term, transform: Expr) -> Expr:
    return Expr(kind=bpy.types.GeometryNodeTransform, inputs=(("Geometry", geometry), ("Mode", "Matrix"), ("Transform", transform)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def realized(geometry: Expr) -> Expr:
    return Expr.of(bpy.types.GeometryNodeRealizeInstances, geometry, socket_type=bpy.types.NodeSocketGeometry)


def world_geometry(info: Expr) -> Expr:
    return placed(realized(info), info.at("Transform", bpy.types.NodeSocketMatrix))


def instance_count(geometry: Expr) -> Expr:
    return Expr.of(bpy.types.GeometryNodeAttributeDomainSize, geometry, members={"component": "INSTANCES"}, socket="Instance Count", socket_type=bpy.types.NodeSocketInt)


def raycast(geometry: Term, direction: Expr, distance: Expr, *, value: Expr | None = None, interpolation: Literal["Interpolated", "Nearest"] = "Interpolated") -> Expr:
    attribute = () if value is None else (("Attribute", value),)
    return Expr(
        kind=bpy.types.GeometryNodeRaycast,
        inputs=(("Target Geometry", geometry), ("Source Position", POSITION), ("Ray Direction", direction), ("Ray Length", distance), ("Interpolation", interpolation), *attribute),
        members={"data_type": STORED_ATTRIBUTES[value.socket_type][0]} if value is not None else {},
        socket="Is Hit",
        socket_type=bpy.types.NodeSocketBool,
    )


def nearest(geometry: Expr, position: Expr, *, element: Literal["POINTS", "FACES"], group: Term = 0, sample_group: Term = 0) -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeProximity,
        inputs=(("Target", geometry), ("Source Position", position), ("Group ID", group), ("Sample Group ID", sample_group)),
        members={"target_element": element},
        socket="Position",
        socket_type=bpy.types.NodeSocketVector,
    )


def within(location: Expr, distance: Term) -> Expr:
    return boolean_math("AND", location.at("Is Valid", bpy.types.NodeSocketBool), location.at("Distance") < distance)


def selected(geometry: Expr, selection: Expr, /, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    return Expr.of(bpy.types.GeometryNodeSeparateGeometry, geometry, selection, members={"domain": domain}, socket_type=bpy.types.NodeSocketGeometry)


def indexed(geometry: Expr, field: Expr, index: Expr, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    return Expr.of(bpy.types.GeometryNodeSampleIndex, geometry, field, index, members={"data_type": STORED_ATTRIBUTES[field.socket_type][0], "domain": domain}, socket_type=field.socket_type)


def point_samples(geometry: Expr, position: Expr, *fields: Expr) -> tuple[Expr, ...]:
    index = Expr.of(bpy.types.GeometryNodeSampleNearest, geometry, position, members={"domain": "POINT"}, socket_type=bpy.types.NodeSocketInt)
    return tuple(indexed(geometry, field, index) for field in fields)


def surface_sample(mesh: Expr, position: Expr, field: Expr, *, group: Term = 0, sample_group: Term = 0) -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeSampleNearestSurface,
        inputs=(("Mesh", mesh), ("Value", field), ("Sample Position", position), ("Group ID", group), ("Sample Group ID", sample_group)),
        members={"data_type": STORED_ATTRIBUTES[field.socket_type][0]},
        socket_type=field.socket_type,
    )


def curve_start(curves: Expr, index: Expr) -> Expr:
    return Expr(kind=bpy.types.GeometryNodeSampleCurve, inputs=(("Curves", curves), ("Factor", 0.0), ("Curve Index", index)), socket="Position", socket_type=bpy.types.NodeSocketVector)


def emission(mask: Term) -> Expr:
    paint = column(mask)
    return switched(paint.at("Exists", bpy.types.NodeSocketBool), 1.0, paint)


# --- [EXPOSURE] ------------------------------------------------------------------------------


@grouped(kind=bpy.types.GeometryNodeTree, members={"is_tool": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.deposit"})
def deposition(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    source: Annotated[Term, bpy.types.NodeSocketObject],
    reach: Annotated[Term, bpy.types.NodeSocketVectorTranslation],
    attribute: Annotated[Term, bpy.types.NodeSocketString],
    *,
    blocker: Annotated[Term, bpy.types.NodeSocketObject] = None,
    source_mask: Annotated[Term, bpy.types.NodeSocketString] = "",
    amount: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 1.0,
    falloff: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 0.0,
) -> Expr:
    """Project a source mask along a bounded world-space vector.

    A blocker interrupts rays before their nearest source. Falloff blends uniform
    and linear attenuation. Coverage fills the unpainted fraction of the
    receiving point attribute. Use the modifier for previews and the node tool
    to retain an exposure on the receiver.

    Returns:
        Receiver geometry with the named float point attribute.
    """
    local = transformed(reach, inverted(receiver_transform()), kind=bpy.types.FunctionNodeTransformDirection)
    extent = vector("LENGTH", local)
    upstream = vector("SCALE", local, -1.0)
    hit = raycast(object_info(source, relative=True), upstream, extent, value=emission(source_mask))
    distance = hit.at("Hit Distance")
    shield = raycast(object_info(blocker, relative=True), upstream, distance)
    intensity = math("MULTIPLY", amount, hit.at("Attribute"), clamp=True) * (1.0 - falloff * (distance / extent))
    received = switched(hit, 0.0, switched(shield, intensity, 0.0))
    return stored(geometry, attribute, mixed(received, column(attribute), 1.0))


# --- [RUNOFF] --------------------------------------------------------------------------------


@grouped(kind=bpy.types.GeometryNodeTree, members={"is_tool": True, "is_modifier": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.runoff"})
def runoff(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    source: Annotated[Term, bpy.types.NodeSocketObject],
    gravity: Annotated[Term, bpy.types.NodeSocketVector],
    attribute: Annotated[Term, bpy.types.NodeSocketString],
    *,
    guides: Annotated[Term, bpy.types.NodeSocketObject] = None,
    blocker: Annotated[Term, bpy.types.NodeSocketObject] = None,
    feeder: Annotated[Term, bpy.types.NodeSocketObject] = None,
    release: Annotated[Term, bpy.types.NodeSocketVectorTranslation] = (0.0, 0.0, -1.0),
    intake: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.10,
    width: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.06,
    source_mask: Annotated[Term, bpy.types.NodeSocketString] = "",
    amount: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 1.0,
    uptake: Annotated[Scalar, bpy.types.NodeSocketFloat] = 0.45,
    breakup: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 0.25,
    feeder_release: Annotated[Term, bpy.types.NodeSocketString] = "",
) -> Expr:
    """Deposit guided runoff from first contact with the receiving mesh.

    Source vertices emit along the world-space release vector. A blocker before
    the receiver prevents contact. Each open guide spline starts within intake
    distance of an impact and ends at lost support or an uphill turn.
    Width sets the outer wet radius. Uptake sets absorption per world scene
    unit of travel, with slower drainage on shallow slopes. Breakup varies
    width and coverage. Without guides, the field records the impact footprint.
    Each source vertex marks a release site. With a feeder, it inherits
    nearby feeder coverage from source_mask or the output attribute.
    Supply a Boolean feeder_release attribute to restrict pickup to marked
    feeder vertices within intake distance of the source.

    Bind a fresh attribute for live moisture. Execute the node tool with a
    separate attribute to retain coverage on the original points.

    Returns:
        Receiver geometry with the named float point attribute.
    """
    flux_name = ".runoff_flux"
    facing_name = ".runoff_normal"
    island_name = ".runoff_island"
    receiver = receiver_transform()
    surface = placed(geometry, receiver)
    position = transformed(POSITION, receiver)
    normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=bpy.types.NodeSocketVector)
    island = Expr.of(bpy.types.GeometryNodeInputMeshIsland, socket_type=bpy.types.NodeSocketInt)
    normal_transform = Expr.of(bpy.types.FunctionNodeTransposeMatrix, inverted(receiver), socket_type=bpy.types.NodeSocketMatrix)
    world_normal = vector("NORMALIZE", transformed(normal, normal_transform, kind=bpy.types.FunctionNodeTransformDirection))
    direction = vector("NORMALIZE", release)
    down = vector("NORMALIZE", gravity)
    hit = raycast(surface, direction, vector("LENGTH", release), value=island, interpolation="Nearest")
    shielded = raycast(world_geometry(object_info(blocker)), direction, hit.at("Hit Distance"))
    flux = column(flux_name)
    facing = column(facing_name, bpy.types.NodeSocketVector)
    component = column(island_name, bpy.types.NodeSocketInt)
    radius = Expr.of(bpy.types.GeometryNodeInputRadius)
    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt)

    feeder_instance = object_info(feeder, instance=True)
    upstream = world_geometry(feeder_instance)
    coverage = column(switched(compare("EQUAL", source_mask, ""), source_mask, attribute))
    feeder_sites = selected(upstream, column(feeder_release, bpy.types.NodeSocketBool))
    (site_dose,) = point_samples(feeder_sites, POSITION, coverage)
    from_sites = switched(within(nearest(feeder_sites, POSITION, element="POINTS"), intake), 0.0, site_dose)
    from_surface = switched(within(nearest(upstream, POSITION, element="FACES"), intake), 0.0, surface_sample(upstream, POSITION, coverage))
    available = switched(compare("EQUAL", feeder_release, ""), from_sites, from_surface)
    discharge = emission(source_mask) * switched(instance_count(feeder_instance) > 0.0, 1.0, available)
    impact = hit.at("Hit Position", bpy.types.NodeSocketVector)
    outlets = stored(world_geometry(object_info(source)), flux_name, discharge)
    outlets = stored(outlets, facing_name, hit.at("Hit Normal", bpy.types.NodeSocketVector))
    outlets = stored(outlets, island_name, hit.at("Attribute", bpy.types.NodeSocketInt))
    active = boolean_math("AND", boolean_math("AND", hit, boolean_math("NOT", shielded)), boolean_math("AND", flux > 0.0, compare("GREATER_THAN", width, 0.0)))
    contacts = Expr(
        kind=bpy.types.GeometryNodeMeshToPoints,
        inputs=(("Mesh", outlets), ("Selection", active), ("Position", impact), ("Radius", width)),
        members={"mode": "VERTICES"},
        socket="Points",
        socket_type=bpy.types.NodeSocketGeometry,
    )
    groups = Expr(kind=bpy.types.GeometryNodeSplitToInstances, inputs=(("Geometry", contacts), ("Group ID", component)), socket="Instances", socket_type=bpy.types.NodeSocketGeometry)

    def patch(points: Expr) -> Expr:
        center, land_normal, spread, dose = point_samples(points, position, POSITION, facing, radius, flux)
        offset = position - center
        horizontal = offset - vector("PROJECT", offset, land_normal)
        edge = math("MULTIPLY", vector("LENGTH", horizontal) / spread, 1.0, clamp=True)
        depth = math("MULTIPLY", 1.0 - 2.0 * abs(vector("DOT_PRODUCT", offset, land_normal)) / spread, 1.0, clamp=True)
        alignment = math("MULTIPLY", vector("DOT_PRODUCT", world_normal, land_normal), 1.0, clamp=True)
        return (1.0 - edge) ** 2.0 * depth * alignment * dose

    routes = world_geometry(object_info(guides))
    head_island = surface_sample(surface, curve_start(routes, index), island)
    open_spline = boolean_math("NOT", Expr.of(bpy.types.GeometryNodeInputSplineCyclic, socket_type=bpy.types.NodeSocketBool))
    curves = selected(stored(routes, island_name, head_island, domain="CURVE"), boolean_math("AND", open_spline, head_island.at("Is Valid", bpy.types.NodeSocketBool)), domain="CURVE")

    def guided(points: Expr, group: Expr) -> Expr:
        paths = selected(curves, compare("EQUAL", component, group), domain="CURVE")
        resampled = Expr(
            kind=bpy.types.GeometryNodeResampleCurve, inputs=(("Curve", paths), ("Mode", "Length"), ("Length", math("DIVIDE", width, 8.0))), socket="Curve", socket_type=bpy.types.NodeSocketGeometry
        )
        spline = Expr.of(bpy.types.GeometryNodeCurveOfPoint, socket_type=bpy.types.NodeSocketInt)
        start = curve_start(resampled, spline)
        contact = nearest(points, start, element="POINTS")
        (supply,) = point_samples(points, start, flux)
        supply = switched(within(contact, intake), 0.0, supply * (1.0 - contact.at("Distance") / intake))
        supported = nearest(surface, POSITION, element="FACES", group=island, sample_group=group)
        land_normal = surface_sample(surface, POSITION, normal, group=island, sample_group=group)
        drainage = down - vector("PROJECT", down, land_normal)
        tangent = Expr.of(bpy.types.GeometryNodeInputTangent, socket_type=bpy.types.NodeSocketVector)
        incline = vector("DOT_PRODUCT", drainage, tangent)
        attached = boolean_math("AND", within(supported, math("MULTIPLY", width, 0.5)), compare("GREATER_EQUAL", incline, 0.0))

        def accumulated(field: Expr) -> Expr:
            return Expr(
                kind=bpy.types.GeometryNodeAccumulateField,
                inputs=(("Value", field), ("Group Index", spline)),
                members={"data_type": STORED_ATTRIBUTES[field.socket_type][0], "domain": "POINT"},
                socket="Leading",
                socket_type=field.socket_type,
            )

        length = Expr.of(bpy.types.GeometryNodeSplineLength)
        steps = length.at("Point Count", bpy.types.NodeSocketInt) - 1.0
        point = Expr.of(bpy.types.GeometryNodeSplineParameter, socket="Index", socket_type=bpy.types.NodeSocketInt)
        distance = switched(point > 0.0, 0.0, length / steps) * (2.0 - math("MULTIPLY", incline, 1.0, clamp=True))
        retained = math("EXPONENT", -accumulated(distance) * math("MAXIMUM", uptake, 0.0))
        openness = Expr(kind=bpy.types.ShaderNodeTexNoise, inputs=(("Vector", POSITION), ("Scale", math("DIVIDE", 1.0, width)), ("Detail", 1.0)), socket="Fac")
        spread = mixed(breakup, 1.0, openness)
        film = switched(accumulated(switched(attached, 1, 0)) < 1.0, 0.0, supply * retained * spread)
        wet = stored(stored(resampled, flux_name, film), facing_name, land_normal)
        wet = Expr(kind=bpy.types.GeometryNodeSetCurveRadius, inputs=(("Curve", wet), ("Radius", width * spread * math("SQRT", retained))), socket="Curve", socket_type=bpy.types.NodeSocketGeometry)
        samples = Expr.of(bpy.types.GeometryNodeCurveToPoints, wet, members={"mode": "EVALUATED"}, socket_type=bpy.types.NodeSocketGeometry)
        return Expr(kind=bpy.types.GeometryNodeSetPosition, inputs=(("Geometry", selected(samples, flux > 0.0)), ("Position", supported)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)

    def deposit(iteration: Expr, held: Mapping[str, Expr]) -> Mapping[str, Term]:
        group = indexed(groups, groups.at("Group ID", bpy.types.NodeSocketInt), iteration, domain="INSTANCE")
        points = realized(selected(groups, compare("EQUAL", index, iteration), domain="INSTANCE"))
        samples = guided(points, group)
        guide_count = Expr.of(bpy.types.GeometryNodeAttributeDomainSize, samples, members={"component": "POINTCLOUD"}, socket_type=bpy.types.NodeSocketInt)
        trail = switched(guide_count > 0.0, 0.0, patch(samples))
        dose = switched(compare("GREATER_THAN", width, 0.0), 0.0, math("MULTIPLY", amount, math("MAXIMUM", patch(points), trail), clamp=True))
        return {"Geometry": stored(held["Geometry"], attribute, mixed(dose, column(attribute), 1.0), selection=compare("EQUAL", island, group))}

    initial = stored(geometry, attribute, column(attribute))
    return repeat_zone(instance_count(groups), (("Geometry", bpy.types.NodeSocketGeometry, initial),), deposit)["Geometry"]


# --- [EXPORTS] -------------------------------------------------------------------------------

__all__ = ["deposition", "runoff"]
