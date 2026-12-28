"""Live shader nodes of an object baked to the surface properties every design, tile and texture set states."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import batched, chain
from math import tau
from typing import Final

import bpy
from expression import Error, Ok
from mathutils import Color
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.snapshots.restoration import temporary
from rasm.image_data.pixels.arrays import pixels
from rasm.materials.baking.cycles import bake_maps
from rasm.materials.baking.passes import Bake, Closures, Displacement, ShaderField
from rasm.materials.baking.positions import SurfaceDomain
from rasm.materials.baking.routing import closure_inputs, closure_nodes, displacement_sources
from rasm.materials.surfaces.anisotropy import geometry_normal
from rasm.materials.surfaces.closures import openpbr_role, openpbr_term, PRINCIPLED_INPUTS, stock_default
from rasm.materials.surfaces.inputs import arithmetic, product
from rasm.materials.surfaces.normals import tangent_normal
from rasm.nodes.expressions.terms import Expr, rotated, Scalar, Term, vector
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, completed, Fault, Outcome, Reason
from rasm.textures.materials.listing import Listing, packaged_listing, Plane
from rasm.textures.materials.maps import COVERAGE, MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

_ROLES: Final[Mapping[str, str]] = {native: role for role, native in PRINCIPLED_INPUTS.items() if native is not None}
_BODY: Final = "body"
_CLEAR: Final = "clear"
_NORMAL: Final = "geometry_normal"
_COAT_NORMAL: Final = "geometry_coat_normal"
_STRETCH: Final = "stretch"
_LOBES: Final[Mapping[str, tuple[tuple[str, int], ...]]] = {
    _BODY: (
        ("base_color", 3),
        ("base_weight", 1),
        ("base_metalness", 1),
        ("base_diffuse_roughness", 1),
        ("specular_color", 3),
        ("specular_weight", 1),
        ("specular_roughness", 1),
        ("specular_ior", 1),
        ("geometry_thin_walled", 1),
        (_STRETCH, 2),
        (_NORMAL, 3),
    ),
    "transmission_weight": (("transmission_color", 3), ("transmission_depth", 1), ("transmission_scatter", 3), ("transmission_scatter_anisotropy", 1), ("dispersion", 1)),
    "subsurface_weight": (("subsurface_color", 3), ("subsurface_reach", 3), ("subsurface_scatter_anisotropy", 1)),
    "coat_weight": (("coat_color", 3), ("coat_roughness", 1), ("coat_ior", 1), ("coat_darkening", 1), (_COAT_NORMAL, 3)),
    "fuzz_weight": (("fuzz_color", 3), ("fuzz_roughness", 1)),
    "thin_film_weight": (("thin_film_thickness", 1), ("thin_film_ior", 1)),
    "emission_luminance": (("emission_color", 3),),
}
_POWERS: Final[Mapping[str, float]] = {"specular_roughness": 4.0, "coat_roughness": 4.0}

# --- [TYPES] ----------------------------------------------------------------------------

type _Lane = tuple[str, str | None, int]

# --- [OPERATIONS] -----------------------------------------------------------------------


def bake_nodes(context: bpy.types.Context, domain: SurfaceDomain, /, *, white_luminance: float = 203.0, padding: int = 8, listing: Listing | None = None) -> Outcome[MaterialMaps]:
    """Bakes the materials an object wears, as they stand in the shader editor, on the texels of a domain.

    Every closure gives its own values and the shaders that mix them weigh those by area, inside node
    groups too. A value counts by the share of the lobe that carries it. Relief is what displaces the
    mesh, in meters, and the normal adds what bump and normal maps tilt beyond it. Runs in Cycles on
    any system, and leaves every material as it was.

    Returns:
        The properties a design bake gives, or a fault naming a closure that has no such properties.
    """
    if (scene := context.scene) is None:
        return Error(Fault.of(Reason.ABSENT, context, member="scene"))
    unit = length_scale(scene.unit_settings)
    trees = nested((slot.material.node_tree for slot in domain.receiver.material_slots if slot.material is not None and slot.material.node_tree is not None), muted=False)
    shaders = tuple(tree for tree in trees if isinstance(tree, bpy.types.ShaderNodeTree))
    values = partial(_values, domain.uv_map)

    def surveyed(closure: bpy.types.Node, /) -> Outcome[dict[str, Term]]:
        inputs, _ = closure_inputs(closure)
        stated = values(closure, inputs)
        return Error(Fault.of(Reason.OUTSIDE, closure.id_data, closure.bl_idname, member="closures that state a surface")) if stated is None else Ok(stated)

    def baked(held: Listing, closures: tuple[dict[str, Term], ...], /) -> Outcome[MaterialMaps]:
        slots = domain.receiver.material_slots
        unknown = not slots or any(slot.material is None for slot in slots) or any(isinstance(node, bpy.types.ShaderNodeAddShader) for tree in shaders for node in tree.nodes)
        uniform, lanes = _planned(closures, unknown=unknown)
        rows, columns = domain.shape
        target = Bake(image=(columns, rows), clear=True, margin=0, displaced=False)
        packs = tuple(batched(lanes, 3))

        def shown(pack: tuple[_Lane, ...], closure: bpy.types.Node, inputs: Mapping[str, Term], /) -> tuple[Scalar, Scalar, Scalar]:
            stated = values(closure, inputs) or {}
            first, second, third = (*(_weighed(stated, lane) for lane in pack), 0.0, 0.0)[:3]
            return first, second, third

        raised = (Displacement(), ShaderField(value=geometry_normal())) if any(map(displacement_sources, shaders)) else ()
        passes = tuple(msgspec.structs.replace(target, source=source) for source in (*raised, *(Closures(lanes=partial(shown, pack)) for pack in packs)))

        def assembled(images: tuple[Plane, ...], /) -> MaterialMaps:
            relief, planes = (tuple(image[..., :3] for image in part) for part in (images[: len(raised)], images[len(raised) :]))
            covered = domain.charts > 0
            sums: dict[_Lane, Plane | float] = uniform | {lane: plane[..., index] for pack, plane in zip(packs, planes, strict=True) for index, lane in enumerate(pack)}
            height = numpy.prod(relief, axis=0).sum(axis=-1, keepdims=True) * unit if relief else numpy.zeros((*domain.shape, 1), numpy.float32)
            maps = MaterialMaps.of(held, _properties(sums, height, covered, domain.pitch, unit, white_luminance), pitch=domain.pitch, uv_map=domain.uv_map)
            return maps.extended(padding)

        return _baked(context, domain, passes).map(assembled)

    listed = packaged_listing() if listing is None else Ok(listing)
    return listed.bind(lambda held: accumulated(surveyed(closure) for tree in shaders for closure in closure_nodes(tree)).bind(partial(baked, held)))


def _baked(context: bpy.types.Context, domain: SurfaceDomain, passes: Iterable[Bake], /) -> Outcome[tuple[Plane, ...]]:
    """Bakes on the object itself, or on a copy of its evaluated mesh where a modifier makes the UV layer."""
    receiver, (across, up) = domain.receiver, domain.corner
    tiles = () if domain.corner == (0, 0) else (1001 + across + 10 * up,)

    def run(scope: ExitStack, target: bpy.types.Object, /) -> Outcome[tuple[Plane, ...]]:
        def read(images: tuple[bpy.types.Image, ...], /) -> Outcome[tuple[Plane, ...]]:
            scope.callback(bpy.data.batch_remove, ids=images)
            return completed(pixels(image).map(lambda plane: plane[::-1]) for image in images)

        return bake_maps(context, target, passes, uv_map=domain.uv_map, tiles=tiles).bind(read)

    with ExitStack() as scope:
        if isinstance(receiver.data, bpy.types.Mesh) and domain.uv_map in receiver.data.uv_layers:
            return run(scope, receiver)
        return bpy_call(receiver, _evaluated, scope, context, receiver).bind(partial(run, scope))


def _evaluated(scope: ExitStack, context: bpy.types.Context, receiver: bpy.types.Object, /) -> bpy.types.Object:
    graph = context.evaluated_depsgraph_get()
    mesh = bpy.data.meshes.new_from_object(receiver.evaluated_get(graph), preserve_all_data_layers=True, depsgraph=graph)
    scope.callback(bpy.data.meshes.remove, mesh)
    copied = bpy.data.objects.new(receiver.name, mesh)
    scope.callback(bpy.data.objects.remove, copied)
    copied.matrix_world = receiver.matrix_world
    if context.scene is not None:
        context.scene.collection.objects.link(copied)
    temporary(scope, receiver, hide_render=True)
    return copied


# --- [CLOSURES]


def _values(uv_map: str, closure: bpy.types.Node, inputs: Mapping[str, Term], /) -> dict[str, Term] | None:
    """States a closure in OpenPBR terms, those it leaves alone missing, or `None` for one no surface property describes.

    `body` is 1 for a closure that covers what lies behind it, and `clear` the share it lets through.

    Returns:
        Terms by OpenPBR input, over numbers and the expressions that stand for linked inputs.
    """
    read = inputs.get
    color, rough, bent = read("Color"), read("Roughness"), {"Normal": read("Normal")}
    matte: dict[str, Term] = {_BODY: 1.0, "specular_weight": 0.0}
    match closure:
        case bpy.types.ShaderNodeBsdfOpenPBR():
            stated = {openpbr_term(name): term for name, term in inputs.items()}
            stretch = _stretched(uv_map, stated.get("specular_roughness_anisotropy"), stated.get("geometry_tangent"), None)
            normals = {"Normal": stated.get("geometry_normal"), "Coat Normal": stated.get("geometry_coat_normal")}
            clear = arithmetic("SUBTRACT", 1.0, _scalar(stated.get("geometry_opacity", 1.0)))
            reach = _scaled(stated.get("subsurface_radius_scale"), stated.get("subsurface_radius"))
            return {**stated, _BODY: 1.0, _CLEAR: clear, "subsurface_reach": reach, "dispersion": _dispersed(stated), **stretch, **_tilted(uv_map, normals)}
        case bpy.types.ShaderNodeBsdfPrincipled():
            stated = {openpbr_term(_ROLES.get(name, name)): term for name, term in inputs.items()}
            stretch = _stretched(uv_map, _scaled(read("Anisotropic"), 0.9), read("Tangent"), read("Anisotropic Rotation"))
            return {
                **stated,
                **_filmed(inputs),
                _BODY: 1.0,
                _CLEAR: arithmetic("SUBTRACT", 1.0, _scalar(read("Alpha", 1.0))),
                "base_weight": 1.0,
                "specular_weight": arithmetic("MINIMUM", 1.0, _scalar(_scaled(read("Specular IOR Level", 0.5), 2.0))),
                "specular_roughness": _widened(_scalar(rough), _scaled(read("Anisotropic"), 0.9)),
                "transmission_color": read("Base Color"),
                "transmission_depth": 0.0,
                "dispersion": _dispersed(stated),
                "subsurface_color": read("Base Color"),
                "subsurface_reach": _scaled(read("Subsurface Radius"), read("Subsurface Scale")),
                "coat_darkening": 0.0,
                **stretch,
                **_tilted(uv_map, {"Normal": read("Normal"), "Coat Normal": read("Coat Normal")}),
            }
        case bpy.types.ShaderNodeBsdfDiffuse():
            return {**matte, "base_color": color, "base_diffuse_roughness": rough, **_tilted(uv_map, bent)}
        case bpy.types.ShaderNodeBsdfAnisotropic():
            return {_BODY: 1.0, "base_metalness": 1.0, "base_color": color, **_brushed(uv_map, inputs), **_tilted(uv_map, bent)}
        case bpy.types.ShaderNodeBsdfMetallic(fresnel_type=fresnel):
            tint = {"base_color": read("Base Color"), "specular_color": read("Edge Tint")} if fresnel == "F82" else {"base_color": _reflectance(read("IOR"), read("Extinction"))}
            return {_BODY: 1.0, "base_metalness": 1.0, **tint, **_brushed(uv_map, inputs), **_filmed(inputs), **_tilted(uv_map, bent)}
        case bpy.types.ShaderNodeBsdfGlass() | bpy.types.ShaderNodeBsdfRefraction():
            shine = {} if isinstance(closure, bpy.types.ShaderNodeBsdfGlass) else {"specular_weight": 0.0}
            through = {"transmission_weight": 1.0, "transmission_color": color, "specular_ior": read("IOR")}
            return {_BODY: 1.0, **through, **shine, **_brushed(uv_map, inputs), **_filmed(inputs), **_tilted(uv_map, bent)}
        case bpy.types.ShaderNodeBsdfTranslucent():
            return {**matte, "geometry_thin_walled": 1.0, "subsurface_weight": 1.0, "subsurface_color": color, **_tilted(uv_map, bent)}
        case bpy.types.ShaderNodeSubsurfaceScattering():
            depth = {"subsurface_weight": 1.0, "subsurface_color": color, "subsurface_reach": _scaled(read("Radius"), read("Scale")), "subsurface_scatter_anisotropy": read("Anisotropy")}
            return {**matte, "base_color": color, **depth, **_tilted(uv_map, bent)}
        case bpy.types.ShaderNodeBsdfSheen():
            return {**matte, "base_weight": 0.0, "fuzz_weight": 1.0, "fuzz_color": color, "fuzz_roughness": rough, **_tilted(uv_map, bent)}
        case bpy.types.ShaderNodeEmission():
            return {**matte, "base_weight": 0.0, "emission_luminance": read("Strength"), "emission_color": color}
        case bpy.types.ShaderNodeBsdfTransparent():
            return {_BODY: 0.0, _CLEAR: 1.0}
        case _:
            return None


def _brushed(uv_map: str, inputs: Mapping[str, Term], /) -> dict[str, Term]:
    """Roughness and stretch of a closure that states its anisotropy as Blender's glossy ones do."""
    amount = _scaled(inputs.get("Anisotropy"), 0.9)
    return {"specular_roughness": _widened(_scalar(inputs.get("Roughness")), amount), **_stretched(uv_map, amount, inputs.get("Tangent"), inputs.get("Rotation"))}


def _filmed(inputs: Mapping[str, Term], /) -> dict[str, Term]:
    """Film of a closure that states its thickness in nanometers and has one wherever that is above 0."""
    thickness = _scaled(inputs.get("Thin Film Thickness", 0.0), 0.001)
    present = float(thickness > 0.0) if isinstance(thickness, int | float) else arithmetic("GREATER_THAN", _scalar(thickness), 0.0)
    return {"thin_film_weight": present, "thin_film_thickness": thickness, "thin_film_ior": inputs.get("Thin Film IOR")}


def _dispersed(stated: Mapping[str, Term], /) -> Scalar:
    """Reciprocal of the Abbe number."""
    return arithmetic("DIVIDE", _scalar(stated.get("transmission_dispersion_scale", 0.0)), _scalar(stated.get("transmission_dispersion_abbe_number", 20.0)))


def _scalar(term: Term, /) -> Scalar:
    """One number of a term, that of its first lane where it holds several."""
    match term:
        case tuple() | Expr(socket_type=bpy.types.NodeSocketColor | bpy.types.NodeSocketVector):
            return _lane(term, 0)
        case Expr():
            return term
        case bool() | int() | float():
            return float(term)
        case _:
            return 0.0


def _lane(term: Term, index: int, /) -> Scalar:
    match term:
        case tuple():
            return float(term[index])
        case Expr() if term.socket_type is bpy.types.NodeSocketColor:
            return term[("Red", "Green", "Blue")[index]]
        case Expr() if term.socket_type is bpy.types.NodeSocketVector:
            return term[("X", "Y", "Z")[index]]
        case _:
            return _scalar(term)


def _scaled(term: Term, factor: Term, /) -> Term:
    """Scales a number or three lanes by one factor, `None` for a missing term."""
    if term is None:
        return None
    scale = _scalar(factor)
    match term:
        case tuple() if isinstance(scale, int | float):
            return tuple(float(lane) * scale for lane in term[:3])
        case tuple():
            return vector("SCALE", tuple(term[:3]), scale)
        case Expr(socket_type=kind) if kind in {bpy.types.NodeSocketColor, bpy.types.NodeSocketVector}:
            return vector("SCALE", term, scale)
        case _:
            return product(_scalar(term), scale)


def _reflectance(ior: Term, extinction: Term, /) -> Term:
    """Color of a conductor head-on from its complex index of refraction in each band."""

    def band(index: int, /) -> Scalar:
        n, k = _lane(ior, index), _lane(extinction, index)
        absorbed = arithmetic("MULTIPLY", k, k)
        away, toward = (arithmetic("ADD", arithmetic("POWER", arithmetic(step, n, 1.0), 2.0), absorbed) for step in ("SUBTRACT", "ADD"))
        return arithmetic("DIVIDE", away, toward)

    red, green, blue = map(band, range(3))
    return (
        (red, green, blue)
        if isinstance(red, int | float) and isinstance(green, int | float) and isinstance(blue, int | float)
        else Expr(kind=bpy.types.ShaderNodeCombineColor, inputs=(("Red", red), ("Green", green), ("Blue", blue)), members={"mode": "RGB"}, socket=0, socket_type=bpy.types.NodeSocketColor)
    )


def _widened(roughness: Scalar, anisotropy: Term, /) -> Scalar:
    """Roughness by the mean of both squared widths, from one that states their product."""
    amount = _scalar(anisotropy)
    if amount == 0.0:
        return roughness
    ratio = arithmetic("SUBTRACT", 1.0, amount)
    spread = arithmetic("MULTIPLY", 0.5, arithmetic("ADD", ratio, arithmetic("DIVIDE", 1.0, ratio)))
    return arithmetic("MULTIPLY", roughness, arithmetic("POWER", spread, 0.25))


def _stretched(uv_map: str, anisotropy: Term, tangent: Term, turns: Term, /) -> dict[str, Term]:
    """Stretch of a highlight as a vector at twice its angle in the UV frame, along U where nothing states a tangent."""
    amount = _scalar(anisotropy)
    if amount == 0.0:
        return {_STRETCH: (0.0, 0.0)}
    turned = _scalar(turns)
    if tangent is None and isinstance(turned, int | float):
        angle = 2.0 * tau * turned
        return {_STRETCH: _paired(product(amount, float(numpy.cos(angle))), product(amount, float(numpy.sin(angle))))}
    u, v, _ = _frame(uv_map)
    axis = rotated(u if tangent is None else tangent, arithmetic("MULTIPLY", turned, tau), geometry_normal())
    along, up = vector("DOT_PRODUCT", axis, u), vector("DOT_PRODUCT", axis, v)
    angle = arithmetic("MULTIPLY", 2.0, arithmetic("ARCTAN2", up, along))
    return {_STRETCH: _paired(product(amount, arithmetic("COSINE", angle)), product(amount, arithmetic("SINE", angle)))}


def _paired(first: Scalar, second: Scalar, /) -> Term:
    if isinstance(first, int | float) and isinstance(second, int | float):
        return float(first), float(second)
    return Expr(kind=bpy.types.ShaderNodeCombineXYZ, inputs=(("X", first), ("Y", second)), socket=0, socket_type=bpy.types.NodeSocketVector)


def _frame(uv_map: str, /) -> tuple[Expr, Expr, Expr]:
    """U, V and outward directions of the surface in the world."""
    return tangent_normal((1.0, 0.0, 0.0), uv_map=uv_map, signed=True), tangent_normal((0.0, 1.0, 0.0), uv_map=uv_map, signed=True), geometry_normal()


def _tilted(uv_map: str, normals: Mapping[str, Term], /) -> dict[str, Term]:
    """States shading normals in the UV frame, straight out where nothing tilts them."""
    names = {"Normal": _NORMAL, "Coat Normal": _COAT_NORMAL}

    def local(normal: Term, /) -> Term:
        if normal is None:
            return 0.0, 0.0, 1.0
        x, y, z = (vector("DOT_PRODUCT", normal, axis) for axis in _frame(uv_map))
        return Expr(kind=bpy.types.ShaderNodeCombineXYZ, inputs=(("X", x), ("Y", y), ("Z", z)), socket=0, socket_type=bpy.types.NodeSocketVector)

    return {names[name]: local(normal) for name, normal in normals.items()}


# --- [LANES]


def _weighed(stated: Mapping[str, Term], lane: _Lane, /) -> Scalar:
    """Value of one lane times the area its lobe covers, or that area alone for a lane without a value."""
    lobe, name, index = lane
    if lobe == _CLEAR:
        return _scalar(stated.get(_CLEAR, 0.0))
    solid = product(_scalar(stated[_BODY]), arithmetic("SUBTRACT", 1.0, _scalar(stated.get(_CLEAR, 0.0)))) if _BODY in stated else 0.0
    area = solid if lobe == _BODY else product(solid, _scalar(stated.get(lobe, 0.0)))
    return area if name is None else product(area, _value(stated, name, index))


def _value(stated: Mapping[str, Term], name: str, index: int, /) -> Scalar:
    term = stated.get(name)
    if term is None:
        term = {_NORMAL: (0.0, 0.0, 1.0), _COAT_NORMAL: (0.0, 0.0, 1.0), _STRETCH: (0.0, 0.0), "subsurface_reach": (0.0, 0.0, 0.0), "dispersion": 0.0}.get(name)
    value = _lane(stock_default(bpy.types.ShaderNodeBsdfOpenPBR, openpbr_role(name)) if term is None else term, index)
    return value if name not in _POWERS else arithmetic("POWER", value, _POWERS[name])


def _planned(closures: tuple[dict[str, Term], ...], /, *, unknown: bool) -> tuple[dict[_Lane, Plane | float], tuple[_Lane, ...]]:
    """Tells the lanes every closure agrees on from those that need a bake, leaving out lobes no closure has. `unknown` says closures add up or are not all here, so agreement proves nothing.

    Returns:
        Uniform lanes by their weighed value, and lanes to bake.
    """

    def alike(lane: _Lane, /) -> float | None:
        found = {_weighed(stated, lane) for stated in closures}
        first = next(iter(found), 0.0)
        return float(first) if len(found) == 1 and isinstance(first, int | float) and (not unknown or first == 0.0) else None

    lobes = tuple(lobe for lobe in _LOBES if alike((lobe, None, 0)) != 0.0)
    lanes: tuple[_Lane, ...] = ((_CLEAR, None, 0), *chain.from_iterable(((lobe, None, 0), *((lobe, name, index) for name, count in _LOBES[lobe] for index in range(count))) for lobe in lobes))
    known = {lane: value for lane in lanes if (value := alike(lane)) is not None}
    return dict(known), tuple(lane for lane in lanes if lane not in known)


# --- [MAPS]


def _properties(sums: Mapping[_Lane, Plane | float], height: Plane, covered: NDArray[numpy.bool_], pitch: float, unit: float, white_luminance: float, /) -> tuple[tuple[str, Plane], ...]:
    """Divides the weighed lanes by the area behind them and states them as listed properties."""
    tiny = float(numpy.finfo(numpy.float32).eps)
    mask = covered[..., None]
    solid = 1.0 - numpy.clip(_plane(sums, (_CLEAR, None, 0)), 0.0, 1.0)

    def share(lobe: str, /) -> Plane:
        held = _plane(sums, (lobe, None, 0)) / numpy.maximum(solid, tiny)
        return numpy.where(mask, held if lobe == "emission_luminance" else numpy.clip(held, 0.0, 1.0), 0.0)

    def value(lobe: str, name: str, /) -> Plane:
        """Mean of a value over the lobe that carries it, the usual one where the lobe is absent so samples between texels keep their color."""
        area = _plane(sums, (lobe, None, 0))
        lanes = numpy.concatenate(numpy.broadcast_arrays(*(_plane(sums, (lobe, name, index)) for index in range(dict(_LOBES[lobe])[name]))), axis=-1)
        whole = numpy.broadcast_to(area, (*numpy.broadcast_shapes(lanes.shape[:2], area.shape[:2]), 1))
        usual = lanes.mean(axis=(0, 1), dtype=numpy.float64) / max(float(area.mean(dtype=numpy.float64)), tiny)
        mean = numpy.where(whole > tiny, lanes / numpy.maximum(whole, tiny), usual).astype(numpy.float32)
        return numpy.maximum(mean, 0.0) ** (1.0 / _POWERS[name]) if name in _POWERS else mean

    def held(lobe: str, /) -> bool:
        return (lobe, None, 0) in sums

    linear = numpy.array([Color(axis).from_scene_linear_to_rec709_linear()[:] for axis in numpy.eye(3).tolist()], numpy.float32)
    body = partial(value, _BODY)

    planes: dict[str, Plane] = {"geometry_opacity": numpy.where(mask, solid, 1.0), COVERAGE: mask.astype(numpy.float32), "height": numpy.where(mask, height, 0.0)}
    if held(_BODY):
        color, metalness, tint, shine = body("base_color"), body("base_metalness"), body("specular_color"), body("specular_weight")
        roughness, moment = _slopes(body("specular_roughness"), body(_STRETCH))
        planes |= {
            "base_color": _joined(color @ linear, body("base_weight")),
            "conductor": _joined(color @ linear, metalness),
            "edge_tint": tint @ linear,
            "conductor_weight": shine,
            "base_diffuse_roughness": body("base_diffuse_roughness"),
            "specular_color": _joined(tint @ linear, shine),
            "specular_roughness": roughness,
            "specular_ior": body("specular_ior"),
            "anisotropy": moment,
            "geometry_thin_walled": body("geometry_thin_walled"),
            **_faced(_NORMAL, body(_NORMAL), planes["height"], covered, pitch),
        }
    if held("transmission_weight"):
        through = partial(value, "transmission_weight")
        clear = numpy.clip(through("transmission_color"), tiny, 1.0)
        optical = -numpy.log(clear)
        planes |= {
            "transmission_color": _joined(clear @ linear, share("transmission_weight")),
            "transmission_depth": through("transmission_depth") * unit,
            "scattering": numpy.clip(through("transmission_scatter") / numpy.maximum(optical, tiny), 0.0, 1.0) @ linear,
            **{name: through(name) for name in ("transmission_scatter_anisotropy", "dispersion")},
        }
    if held("subsurface_weight"):
        below = partial(value, "subsurface_weight")
        planes |= {
            "subsurface_color": _joined(below("subsurface_color") @ linear, share("subsurface_weight")),
            "subsurface_radius_scale": below("subsurface_reach") * unit,
            "subsurface_scatter_anisotropy": below("subsurface_scatter_anisotropy"),
        }
    if held("coat_weight"):
        coat = partial(value, "coat_weight")
        planes |= {
            "coat_color": _joined(coat("coat_color") @ linear, share("coat_weight")),
            **{name: coat(name) for name in ("coat_roughness", "coat_ior", "coat_darkening")},
            **(_faced(_COAT_NORMAL, coat(_COAT_NORMAL), planes["height"], covered, pitch) if _NORMAL in planes or _is_tilted(coat(_COAT_NORMAL)) else {}),
        }
    if held("fuzz_weight"):
        fuzz = partial(value, "fuzz_weight")
        planes |= {"fuzz_color": _joined(fuzz("fuzz_color") @ linear, share("fuzz_weight")), "fuzz_roughness": fuzz("fuzz_roughness")}
    if held("thin_film_weight"):
        film = partial(value, "thin_film_weight")
        planes |= {"thin_film_weight": share("thin_film_weight"), "thin_film_thickness": film("thin_film_thickness"), "thin_film_ior": film("thin_film_ior")}
    if held("emission_luminance"):
        planes |= {"emission_color": _joined(value("emission_luminance", "emission_color") @ linear, share("emission_luminance") * white_luminance)}
    return tuple((name, plane.astype(numpy.float32)) for name, plane in planes.items())


def _plane(sums: Mapping[_Lane, Plane | float], lane: _Lane, /) -> Plane:
    held = sums.get(lane, 0.0)
    return numpy.full((1, 1, 1), held, numpy.float32) if isinstance(held, int | float) else held[..., None]


def _joined(color: Plane, weight: Plane, /) -> Plane:
    shape = numpy.broadcast_shapes(color.shape[:2], weight.shape[:2])
    return numpy.concatenate((numpy.broadcast_to(color, (*shape, 3)), numpy.broadcast_to(weight, (*shape, 1))), axis=-1)


def _slopes(roughness: Plane, stretch: Plane, /) -> tuple[Plane, Plane]:
    """States a stretched highlight as the listing does, by the moment of its slopes with y down and the roughness of a round one."""
    anisotropy = numpy.clip(numpy.linalg.norm(stretch, axis=-1, keepdims=True), 0.0, 0.999)
    narrow = (1.0 - anisotropy) ** 2
    strength = (1.0 - narrow) / (1.0 + narrow)
    direction = numpy.divide(stretch, anisotropy, out=numpy.zeros_like(stretch), where=numpy.broadcast_to(anisotropy > 0.0, stretch.shape))
    return roughness / (1.0 - strength**2) ** 0.125, direction * strength * numpy.array((1.0, -1.0), numpy.float32)


def _is_tilted(normal: Plane, /) -> bool:
    return not numpy.allclose(normal[..., :2], 0.0, atol=1e-4)


def _faced(name: str, normal: Plane, height: Plane, covered: NDArray[numpy.bool_], pitch: float, /) -> dict[str, Plane]:
    """Adds the slope of the displacement to what bump and normal maps tilt, nothing for a body whose relief is all height."""
    if name == _NORMAL and not _is_tilted(normal):
        return {}
    outward = numpy.maximum(normal[..., 2:], 0.05)
    right, up = -normal[..., :1] / outward, -normal[..., 1:2] / outward
    if pitch > 0.0 and min(height.shape[:2]) > 1:
        across, down = (_risen(height[..., 0], covered, axis) / pitch for axis in (1, 0))
        right, up = right + across[..., None], up - down[..., None]
    facing = numpy.concatenate(numpy.broadcast_arrays(-right, -up, numpy.ones_like(right)), axis=-1)
    facing /= numpy.linalg.norm(facing, axis=-1, keepdims=True)
    return {name: facing}


def _risen(height: Plane, covered: NDArray[numpy.bool_], axis: int, /) -> Plane:
    """Rise from texel to texel along an axis, taken from the side that is covered at the edge of a chart."""
    size = height.shape[axis]
    ahead, behind = (numpy.take(height, numpy.clip(numpy.arange(size) + step, 0, size - 1), axis=axis) for step in (1, -1))
    reached, left = (numpy.take(covered, numpy.clip(numpy.arange(size) + step, 0, size - 1), axis=axis) for step in (1, -1))
    steps = reached.astype(numpy.float32) + left
    return (numpy.where(reached, ahead - height, 0.0) + numpy.where(left, height - behind, 0.0)) / numpy.maximum(steps, 1.0)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bake_nodes"]
