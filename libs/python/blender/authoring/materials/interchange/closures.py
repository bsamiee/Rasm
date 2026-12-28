"""Write what a Blender material shades as OpenPBR surfaces, volumes and displacement of MaterialX, and read any MaterialX shading back as Blender shaders."""

from collections.abc import Callable, Mapping
from functools import cache, partial, reduce
from itertools import starmap
from math import tau
from types import MappingProxyType
from typing import Final

import bpy
from MaterialX.PyMaterialXCore import DISPLACEMENT_SHADER_TYPE_STRING, Document, EDF_TYPE_STRING, Node, SURFACE_SHADER_TYPE_STRING, VDF_TYPE_STRING, VOLUME_SHADER_TYPE_STRING
from msgspec.structs import replace
import numpy

from rasm.datablocks.rna.structs import rna_definition
from rasm.materials.interchange.models import index_of_refraction, MODELS, Told
from rasm.materials.interchange.trees import Link, LiveTree, Record, recorded, remember, remembered, Term
from rasm.materials.interchange.values import converted, Frame, frame_axis, InexpressibleError, Inputs, packed, PortValue, Scene
from rasm.materials.surfaces.closures import bsdf, closure_openpbr, openpbr_term, principled_openpbr, usual_value
from rasm.materials.surfaces.inputs import arithmetic, product
from rasm.materials.surfaces.normals import displacement, geometry_normal
from rasm.nodes.expressions.simplification import simplified
from rasm.nodes.expressions.values import broadcast, Expr, Input, vector_math, vector_rotate
from rasm.records.faults import Fault, Faults
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materialx.documents import length_units
from rasm.textures.materialx.networks import Network, Operand
from rasm.textures.materialx.surfaces import OPENPBR, OPENPBR_LENGTHS

# --- [TYPES] ----------------------------------------------------------------------------

type Light = tuple[Input, Input]

# --- [VALUES] ---------------------------------------------------------------------------

_WHITE: Final = (1.0, 1.0, 1.0, 1.0)
_DARK: Final[Mapping[str, Input]] = MappingProxyType({"base_weight": 0.0, "specular_weight": 0.0})
"""A surface that returns no light."""
_PASSING: Final[Mapping[str, Input]] = MappingProxyType({
    "transmission_weight": 1.0,
    "transmission_color": _WHITE,
    "geometry_thin_walled": 1.0,
    "geometry_opacity": 1.0,
    "specular_weight": 0.0,
    "specular_ior": 1.0,
    "specular_roughness": 0.0,
})
"""A surface light passes straight through, which can still give light off."""
_LOBES: Final[Mapping[str, str]] = MappingProxyType({
    "transmission_": "transmission_weight",
    "subsurface_": "subsurface_weight",
    "coat_": "coat_weight",
    "geometry_coat_": "coat_weight",
    "fuzz_": "fuzz_weight",
    "thin_film_": "thin_film_weight",
    "emission_": "emission_luminance",
})
"""Input that turns off those of a lobe, by the start of their names."""
_NONE: Final = (0.0, 0.0, 0.0)
_MIRROR: Final = 0.25
"""Reflectance of the highest index OpenPBR takes, 3, above which a layer hides what is below it."""

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WRITING]


def shader_writer(
    document: Document, live: LiveTree, frame: Frame, lost: Callable[[Faults], None], value: Callable[[Input, str], Operand | None], named: Callable[[Expr], Term], /
) -> Callable[[str, Expr], Node]:
    """Returns a function that writes the surface, volume or displacement of a material, each Blender node kept on what stands for it.

    A part no MaterialX node states raises `InexpressibleError`.

    Args:
        document: Document taking the nodes.
        live: Terms of the material.
        frame: Scene and object the material is read on.
        lost: Takes what MaterialX could not hold.
        value: Writes a term as a MaterialX type.
        named: Names what was written of a term.
    """
    network, units = Network(document), length_units()
    surface = network.definition(OPENPBR, SURFACE_SHADER_TYPE_STRING)
    reach = frame.meters_per_unit / (1.0 if frame.scene_meters is None else frame.scene_meters)
    shaded: dict[Expr, Link] = {}

    def place(expr: Expr, /) -> str:
        return live.places.get(expr.occurrence, rna_definition(expr.kind).name)

    def told(expr: Expr, member: str, cause: str, /, *, reason: TextureReason = TextureReason.APPROXIMATED) -> None:
        lost(Fault.of(reason, place(expr), cause, member=member))

    def node(category: str, kind: str, expr: Expr, /, **inputs: Operand | None) -> Node:
        return network.node(category, kind, place(expr).rpartition(" > ")[2], **{key: held for key, held in inputs.items() if held is not None})

    def kept(made: Node, expr: Expr, /) -> Node:
        remember(made, recorded(expr, lambda held: shaded.get(held.occurrence) or named(held)), frame.units)
        return made

    def optional(expr: Expr, term: Input, member: str, /) -> Operand | None:
        """Writes a direction the surface also stands without."""
        try:
            return value(term, "vector3")
        except InexpressibleError as cause:
            told(expr, member, str(cause.args[-1]))
            return None

    # --- [SURFACE]

    def openpbr(expr: Expr, terms: Mapping[str, Input], /) -> Node:
        """Writes the inputs of OpenPBR that differ from its own defaults, those of a lobe that is off left out."""
        made = node(OPENPBR, SURFACE_SHADER_TYPE_STRING, expr)
        read = {name: term for name, term in terms.items() if all(terms.get(weight, 0.0) not in {None, 0.0} for start, weight in _LOBES.items() if name.startswith(start))}
        for port in surface.getActiveInputs():
            name, kind, unit = port.getName(), port.getType(), OPENPBR_LENGTHS.get(port.getName())
            match name, read.get(name):
                case "geometry_tangent" | "geometry_coat_tangent", tangent:
                    lobe = "coat" if "coat" in name else "specular"
                    turns, normal = terms.get("tangent_turns", 0.0) if lobe == "specular" else 0.0, read.get(name.replace("tangent", "normal"))
                    held = None if read.get(f"{lobe}_roughness_anisotropy") in {None, 0.0} else optional(expr, _turned(tangent, turns, normal), "the direction its highlight stretches along")
                case _, None:
                    held = None
                case "geometry_normal" | "geometry_coat_normal", normal:
                    held = optional(expr, normal, "the relief of its coat" if "coat" in name else "its relief")
                case "emission_luminance", strength:
                    held = value(product(strength, frame.white_luminance), kind)
                case "transmission_depth" | "subsurface_radius", length:
                    held = value(product(length, frame.meters_per_unit / units[str(unit)]), kind)
                case _, term:
                    held = value(term, kind)
            if held is None or (isinstance(held, bool | int | float | tuple) and port.getValue() is not None and numpy.allclose(numpy.asarray(port.getValue(), float), held, atol=1e-6)):
                continue
            stated = network.connect(made, port, held)
            if unit is not None:
                Network.measure(stated, unit)
        return made

    def closure(expr: Expr, leaf: Input, cover: Input, gain: float, lights: tuple[Light, ...], /) -> Node:
        """Writes one closure, covering a share of the surface and lit by the emission added to it. `gain` makes up for the half another closure takes."""
        native = {str(name): term for name, term in leaf.inputs} if isinstance(leaf, Expr) else {}
        glow, terms, unlike = _light(leaf), dict(_DARK), ()
        if glow is None and isinstance(leaf, Expr):
            terms, unlike = closure_openpbr(leaf.kind, native, members=leaf.members)
            terms |= principled_openpbr(native) if leaf.kind is bpy.types.ShaderNodeBsdfPrincipled else {}
        for cause in unlike:
            told(leaf, "its look", cause)
        own = (terms.get("emission_color"), terms.get("emission_luminance", 0.0)) if glow is None else glow
        lit = tuple((color, product(strength, gain)) for color, strength in (own, *lights) if strength not in {None, 0.0})
        if lights and terms.get("geometry_opacity") == 0.0:
            terms |= _PASSING
        if lit:
            color, strength = lit[0] if len(lit) == 1 else (reduce(lambda held, more: simplified(vector_math("ADD", held, more)), starmap(_scaled, lit)), 1.0)
            terms |= {"emission_color": color, "emission_luminance": strength}
        if lights and any(terms.get(name, 0.0) != 0.0 for name in ("coat_weight", "fuzz_weight")):
            told(expr, "the light added to it", "OpenPBR sends all light through the coat and the fuzz")
        if gain != 1.0:
            terms["base_weight"] = product(terms.get("base_weight", 1.0), gain)
            if terms.get("specular_weight", 1.0) != 0.0 and terms.get("base_metalness", 0.0) != 1.0:
                told(leaf, "how bright it is beside the shader added to it", "OpenPBR holds no more than a whole highlight")
        return openpbr(expr, terms | {"geometry_opacity": product(terms.get("geometry_opacity", 1.0), cover)})

    @cache
    def shader(expr: Expr, cover: Input = 1.0, gain: float = 1.0, lights: tuple[Light, ...] = (), /) -> Node:
        """Writes a shader and all it mixes, transparency beside one as its opacity and emission added to one as its own light."""
        leaf, covered, lit = _merged(expr, cover, lights)

        def side(term: Input, gain: float, /) -> Node:
            return shader(term.occurrence, covered, gain, lit) if _is_shader(term) else closure(expr, term, covered, gain, lit)

        match leaf:
            case Expr(kind=bpy.types.ShaderNodeMixShader, inputs=((_, factor), (_, below), (_, above))):
                made = node("mix", SURFACE_SHADER_TYPE_STRING, expr, bg=side(below, gain), fg=side(above, gain), mix=value(_share(factor), "float"))
            case Expr(kind=bpy.types.ShaderNodeAddShader, inputs=((_, first), (_, second))):
                made = node("mix", SURFACE_SHADER_TYPE_STRING, expr, bg=side(first, 2.0 * gain), fg=side(second, 2.0 * gain), mix=0.5)
            case _:
                made = closure(expr, leaf, covered, gain, lit)
        kept(made, expr)
        if cover == gain == 1.0 and not lights:
            shaded[expr] = Link(made.getName())
        return made

    # --- [VOLUME]

    def rate(term: Input, /) -> Operand | None:
        """Writes what a medium does along one Blender unit by the meter."""
        held = value(broadcast(_scaled(term, 1.0 / frame.meters_per_unit), bpy.types.NodeSocketColor), "color3")
        return converted(network, held, "vector3") if isinstance(held, Node) else held

    @cache
    def filling(expr: Expr, /) -> tuple[Node | None, Node | None]:
        """Writes what fills a volume and the light it gives off."""
        native = {str(name): term for name, term in expr.inputs}
        match expr.kind, tuple(native.values()):
            case bpy.types.ShaderNodeMixShader, (factor, below, above):
                sides, category, given = (filled(below), filled(above)), "mix", {"mix": value(_share(factor), "float")}
            case bpy.types.ShaderNodeAddShader, (first, second):
                sides, category, given = (filled(first), filled(second)), "add", {}
            case kind, _ if (rates := _volume_rates(kind, native)) is not None:
                (absorption, scattering), light = rates
                if (phase := str(expr.members.get("phase", "HENYEY_GREENSTEIN"))) != "HENYEY_GREENSTEIN":
                    told(expr, "how it sends light on", f"MaterialX scatters by Henyey and Greenstein, not {phase.replace('_', ' ').title()}")
                if native.get("Blackbody Intensity", 0.0) != 0.0:
                    told(expr, "the glow of its temperature", "MaterialX lights a volume by a color", reason=TextureReason.OMITTED)
                rated = {"absorption": rate(absorption), "scattering": rate(scattering), "anisotropy": value(native.get("Anisotropy", 0.0), "float")}
                medium = node("anisotropic_vdf", VDF_TYPE_STRING, expr, **rated) if absorption != scattering or absorption is not _NONE else None
                glow = None if light is _NONE else converted(network, rate(light), "color3")
                return medium, None if glow is None else node("uniform_edf", EDF_TYPE_STRING, expr, color=glow)
            case _:
                told(expr, "all it fills the volume with", f"MaterialX has no medium like {rna_definition(expr.kind).name}", reason=TextureReason.OMITTED)
                return None, None
        ports = ("bg", "fg") if category == "mix" else ("in1", "in2")
        lanes = zip((VDF_TYPE_STRING, EDF_TYPE_STRING), *sides, strict=True)
        return tuple(node(category, kind, expr, **dict(zip(ports, pair, strict=True)), **given) if any(pair) else None for kind, *pair in lanes)

    def filled(term: Input, /) -> tuple[Node | None, Node | None]:
        return filling(term.occurrence) if isinstance(term, Expr) else (None, None)

    def volume(expr: Expr, /) -> Node:
        vdf, edf = filling(expr)
        if vdf is edf is None:
            raise InexpressibleError(place(expr), "MaterialX has no medium for any part of this volume")
        return kept(node("volume", VOLUME_SHADER_TYPE_STRING, expr, vdf=vdf, edf=edf), expr)

    # --- [DISPLACEMENT]

    def relief(expr: Expr, /) -> Node:
        """Writes how far a surface moves, by a height along its normal or by a vector in its tangent frame."""
        native, space = {str(name): held for name, held in expr.inputs}, str(expr.members.get("space", "OBJECT"))
        scale = product(native.get("Scale", 1.0), reach / (frame.world_scale if space == "WORLD" else 1.0))
        match expr.kind:
            case bpy.types.ShaderNodeDisplacement:
                if native.get("Normal") is not None:
                    told(expr, "the direction it moves in", "MaterialX moves a surface by a height along its own normal")
                moved = value(arithmetic("SUBTRACT", native["Height"], native["Midlevel"]), "float")
            case bpy.types.ShaderNodeVectorDisplacement:
                moved = framed(expr, simplified(vector_math("SUBTRACT", native["Vector"], native["Midlevel"])), space.lower())
            case _:
                scale, moved = reach, framed(expr, expr, "object")
        made = node("displacement", DISPLACEMENT_SHADER_TYPE_STRING, expr, displacement=moved, scale=value(scale, "float"))
        if frame.scene_meters is None:
            Network.measure(Network.stated(made, "displacement"), "meter")
        return kept(made, expr)

    def framed(expr: Expr, move: Input, space: str, /) -> Node:
        """Writes a move in the tangent frame MaterialX reads it in, along the surface, across it and out."""
        offset = value(move, "vector3")
        if space == "tangent":
            lanes = tuple(node("extract", "float", expr, **{"in": offset}, index=index) for index in (0, 2, 1))
        else:
            axes = (network.node(name, "vector3", name, space=space) for name in ("tangent", "bitangent", "normal"))
            lanes = tuple(node("dotproduct", "float", expr, in1=offset, in2=axis) for axis in axes)
        return node("combine3", "vector3", expr, **{f"in{index}": lane for index, lane in enumerate(lanes, 1)})

    outputs: Mapping[str, Callable[[Expr], Node]] = {"Surface": shader, "Volume": volume, "Displacement": relief}
    return lambda output, expr: outputs[output](expr if output == "Displacement" else expr.occurrence)


# --- [TERMS]


def _is_shader(term: Input, /) -> bool:
    return isinstance(term, Expr) and term.socket_type is bpy.types.NodeSocketShader


def _share(factor: Input, /) -> Input:
    """Holds the factor of a mix within the unit interval, as Blender does."""
    if isinstance(factor, Expr):
        return Expr.of(bpy.types.ShaderNodeClamp, factor, 0.0, 1.0, members={"clamp_type": "MINMAX"}, socket_type=bpy.types.NodeSocketFloat)
    return min(max(float(factor), 0.0), 1.0)


def _scaled(color: Input, gain: Input, /) -> Input:
    return color if gain == 1.0 else simplified(vector_math("SCALE", color, gain))


def _is_clear(term: Input, /) -> bool:
    return isinstance(term, Expr) and term.kind is bpy.types.ShaderNodeBsdfTransparent and dict(term.inputs).get("Color") == _WHITE


def _light(term: Input, /) -> Light | None:
    """Reads the color and strength of an emission, or of a color wired in the place of a shader."""
    match term:
        case Expr(kind=bpy.types.ShaderNodeEmission):
            native = dict(term.inputs)
            return native["Color"], native["Strength"]
        case Expr() if not _is_shader(term):
            return term, 1.0
        case _:
            return None


def _merged(term: Input, cover: Input, lights: tuple[Light, ...], /) -> tuple[Input, Input, tuple[Light, ...]]:
    """Finds the shader behind transparency mixed with it and emission added to it, with the share it covers and that light."""
    match term:
        case Expr(kind=bpy.types.ShaderNodeMixShader, inputs=((_, factor), (_, clear), (_, held))) if _is_clear(clear) and not lights:
            return _merged(held, product(cover, _share(factor)), lights)
        case Expr(kind=bpy.types.ShaderNodeMixShader, inputs=((_, factor), (_, held), (_, clear))) if _is_clear(clear) and not lights:
            return _merged(held, product(cover, arithmetic("SUBTRACT", 1.0, _share(factor))), lights)
        case Expr(kind=bpy.types.ShaderNodeAddShader, inputs=((_, held), (_, other))) if (light := _light(other)) is not None:
            return _merged(held, cover, (*lights, light))
        case Expr(kind=bpy.types.ShaderNodeAddShader, inputs=((_, other), (_, held))) if (light := _light(other)) is not None:
            return _merged(held, cover, (*lights, light))
        case _:
            return term, cover, lights


def _turned(tangent: Input, turns: Input, normal: Input, /) -> Input:
    """Reads the direction a highlight stretches along, around the object's own Z where nothing states one."""
    radial = Expr.of(bpy.types.ShaderNodeTangent, socket_type=bpy.types.NodeSocketVector, members={"direction_type": "RADIAL", "axis": "Z", "uv_map": ""})
    along = radial if tangent is None else tangent
    return along if turns == 0.0 else vector_rotate(along, product(turns, tau), geometry_normal() if normal is None else normal)


def _volume_rates(kind: type[bpy.types.Node], native: Mapping[str, Input], /) -> tuple[tuple[Input, Input], Input] | None:
    """States what a volume shader absorbs and scatters, and gives off, along one Blender unit. Nothing for a shader without such rates."""
    color, density = native.get("Color"), native.get("Density", 1.0)

    def missing(held: Input, /) -> Input:
        return simplified(vector_math("SUBTRACT", (1.0, 1.0, 1.0), held))

    match kind:
        case bpy.types.ShaderNodeVolumeAbsorption:
            return (_scaled(missing(color), density), _NONE), _NONE
        case bpy.types.ShaderNodeVolumeScatter:
            return (_NONE, _scaled(color, density)), _NONE
        case bpy.types.ShaderNodeVolumeCoefficients:
            absorption, scattering, light = (native.get(f"{name} Coefficients", _NONE) for name in ("Absorption", "Scatter", "Emission"))
            return (absorption, scattering), _NONE if light == _NONE else light
        case bpy.types.ShaderNodeVolumePrincipled:
            passed = simplified(vector_math("POWER", native["Absorption Color"], (0.5, 0.5, 0.5)))
            absorption = _scaled(simplified(vector_math("MULTIPLY", missing(color), missing(passed))), density)
            return (absorption, _scaled(color, density)), _NONE if native.get("Emission Strength", 0.0) == 0.0 else _scaled(native["Emission Color"], native["Emission Strength"])
        case bpy.types.ShaderNodeEmission:
            return (_NONE, _NONE), _scaled(color, native["Strength"])
        case _:
            return None


# --- [READING]


def read_closure(scene: Scene, category: str, kind: str, inputs: Inputs, node: Node, /) -> Input:
    """Places the Blender shader of a MaterialX closure, a surface or a single lobe as Blender's OpenPBR node.

    Returns:
        The shader, `None` for a closure that shades nothing.

    Raises:
        MaterialXError: Blender has no shader like it.
    """

    def told(member: str, cause: str, /, *, reason: TextureReason = TextureReason.APPROXIMATED) -> None:
        scene.lost(Fault.of(reason, node.getNamePath(), cause, member=member))

    terms = {name: held.term for name, held in inputs.items()}
    match category:
        case "dot":
            return terms["in"]
        case "mix" | "add" | "multiply" | "layer" if kind == DISPLACEMENT_SHADER_TYPE_STRING:
            raise MaterialXError(node.getNamePath(), "Blender moves a surface by one displacement")
        case "mix":
            return _shares(terms["mix"], terms["bg"], terms["fg"])
        case "add":
            return _sum(terms["in1"], terms["in2"])
        case "multiply":
            return _dimmed(terms["in1"], terms["in2"])
        case "layer":
            medium = (port := node.getInput("base")) is not None and port.getType() == VDF_TYPE_STRING
            if medium:
                told("the medium below its surface", "Blender fills a volume from its own output", reason=TextureReason.OMITTED)
            return _layered(terms["top"], None if medium else terms["base"], told)
        case "surface":
            return _shares(terms["opacity"], _transparent(_WHITE), _sum(terms["bsdf"], terms["edf"]))
        case "surface_unlit":
            transmission, share = terms["transmission"], arithmetic("SUBTRACT", 1.0, terms["transmission"])
            emitted = None if share == 0.0 else _emission(terms["emission_color"], product(share, terms["emission"]))
            passed = None if transmission == 0.0 else _transparent(broadcast(_scaled(terms["transmission_color"], transmission), bpy.types.NodeSocketColor))
            return _shares(terms["opacity"], _transparent(_WHITE), _sum(emitted, passed))
        case "convert" | "uniform_edf":
            return _emission(terms["in" if category == "convert" else "color"])
        case "conical_edf" | "measured_edf":
            told("the direction it sends light in", "Blender's emission leaves a surface evenly")
            return _emission(terms["color"])
        case "generalized_schlick_edf":
            if terms["color90"] != _WHITE or terms["color0"] != _WHITE:
                told("the light it gives off toward its edge", "Blender's emission leaves a surface evenly")
            return _dimmed(terms["base"], terms["color0"])
        case "absorption_vdf" | "anisotropic_vdf":
            rates = {f"{name} Coefficients": _scaled(terms.get(port, (0.0, 0.0, 0.0)), scene.meters_per_unit) for name, port in (("Absorption", "absorption"), ("Scatter", "scattering"))}
            given = rates | {"Anisotropy": terms.get("anisotropy", 0.0)}
            return Expr(kind=bpy.types.ShaderNodeVolumeCoefficients, inputs=tuple(given.items()), members={"phase": "HENYEY_GREENSTEIN"}, socket="Volume", socket_type=bpy.types.NodeSocketShader)
        case "volume":
            return _sum(terms["vdf"], _dimmed(terms["edf"], scene.meters_per_unit))
        case "displacement":
            return _displaced(scene, inputs)
        case _ if (model := MODELS.get(category)) is not None:
            found, origin = model(scene, inputs, told), remembered(node, None)
            principled = isinstance(origin, Record) and origin.node == rna_definition(bpy.types.ShaderNodeBsdfPrincipled).identifier and _is_principled(found)
            return replace(bsdf(found), members=origin.members) if principled else _dimmed(_surface(found), terms.get("weight", 1.0))
        case _:
            raise MaterialXError(node.getNamePath(), "Blender has no shader like it", category)


def _is_principled(terms: Mapping[str, Input], /) -> bool:
    """Whether a surface another program changed still is all a Principled BSDF holds."""
    clear, fleshy, coated = (terms[f"{lobe}_weight"] != 0.0 for lobe in ("transmission", "subsurface", "coat"))
    color, tint = terms["base_color"], terms["transmission_color"]
    rooted = isinstance(color, tuple) and isinstance(tint, tuple) and numpy.allclose(numpy.square(tint), color, atol=1e-5) and terms["transmission_depth"] == 0.0
    whole = terms["base_weight"] == 1.0 and terms["thin_film_weight"] in {0.0, 1.0}
    return whole and (not clear or rooted) and (not fleshy or terms["subsurface_color"] == color) and (not coated or terms["coat_darkening"] == terms["coat_roughness_anisotropy"] == 0.0)


def _surface(terms: Mapping[str, Input], /) -> Expr:
    """Places Blender's OpenPBR node, a stretched highlight along the tangent where nothing states another direction."""
    lobes = {"specular": "geometry_tangent", "coat": "geometry_coat_tangent"}
    along = {tangent: frame_axis("tangent") for lobe, tangent in lobes.items() if terms.get(f"{lobe}_roughness_anisotropy") not in {None, 0.0} and terms.get(tangent) is None}
    return bsdf({**terms, **along}, kind=bpy.types.ShaderNodeBsdfOpenPBR)


def _displaced(scene: Scene, inputs: Inputs, /) -> Expr:
    """Reads a move along the normal by a height, or in the tangent frame by a vector."""
    height, scale = inputs["displacement"], product(inputs["scale"].term, scene.distance(PortValue(1.0, unit=inputs["displacement"].unit), scene.meters_per_unit))
    if not isinstance(height.term, tuple) and not (isinstance(height.term, Expr) and height.term.socket_type is bpy.types.NodeSocketVector):
        return displacement(height.term, scale=scale)
    along, across, out = map(height.channel, range(3))
    given = (("Vector", packed((along, out, across), color=False).term), ("Midlevel", 0.0), ("Scale", scale))
    return Expr(kind=bpy.types.ShaderNodeVectorDisplacement, inputs=given, members={"space": "TANGENT"}, socket="Displacement", socket_type=bpy.types.NodeSocketVector)


def _transparent(color: Input, /) -> Expr:
    return Expr(kind=bpy.types.ShaderNodeBsdfTransparent, inputs=(("Color", color),), socket="BSDF", socket_type=bpy.types.NodeSocketShader)


def _emission(color: Input, strength: Input = 1.0, /) -> Expr:
    given = (("Color", broadcast(color, bpy.types.NodeSocketColor)), ("Strength", strength))
    return Expr(kind=bpy.types.ShaderNodeEmission, inputs=given, socket="Emission", socket_type=bpy.types.NodeSocketShader)


def _shares(factor: Input, below: Input, above: Input, /) -> Input:
    """Mixes two shaders, which clamps the factor on its own."""
    match factor:
        case Expr(kind=bpy.types.ShaderNodeClamp, inputs=((_, held), (_, 0.0), (_, 1.0))):
            return _shares(held, below, above)
        case int() | float() if not 0.0 < factor < 1.0:
            return above if factor >= 1.0 else below
        case _:
            return None if below is above is None else Expr.of(bpy.types.ShaderNodeMixShader, factor, below, above, socket_type=bpy.types.NodeSocketShader)


def _sum(first: Input, second: Input, /) -> Input:
    return Expr.of(bpy.types.ShaderNodeAddShader, first, second, socket_type=bpy.types.NodeSocketShader) if isinstance(first, Expr) and isinstance(second, Expr) else second if first is None else first


def _changed(shader: Input, change: Callable[[dict[str, Input]], Mapping[str, Input]], /) -> Input:
    """Restates every OpenPBR surface a shader mixes, and leaves its other shaders."""
    match shader:
        case Expr(kind=bpy.types.ShaderNodeBsdfOpenPBR):
            return _surface(change({openpbr_term(str(name)): term for name, term in shader.inputs}))
        case Expr(kind=bpy.types.ShaderNodeAddShader | bpy.types.ShaderNodeMixShader):
            return replace(shader, inputs=tuple((name, _changed(term, change) if _is_shader(term) else term) for name, term in shader.inputs))
        case _:
            return shader


def _dimmed(shader: Input, gain: Input, /) -> Input:
    """Scales what a shader scatters or emits by a number, or lane by lane by a color."""
    match shader, gain:
        case (None, _) | (_, 1.0) | (_, (1.0, 1.0, 1.0, _)):
            return shader
        case Expr(kind=bpy.types.ShaderNodeEmission, inputs=((_, color), (_, strength))), _:
            many = isinstance(gain, tuple) or (isinstance(gain, Expr) and gain.socket_type is not bpy.types.NodeSocketFloat)
            return _emission(simplified(vector_math("MULTIPLY", color, gain)), strength) if many else _emission(color, product(strength, gain))
        case _, int() | float() | Expr(socket_type=bpy.types.NodeSocketFloat):
            return _shares(gain, None, shader)
        case _:
            return _changed(shader, partial(_tinted, gain))


def _tinted(tint: Input, terms: dict[str, Input], /) -> dict[str, Input]:
    """Multiplies every color a surface returns light in."""
    names = ("base_color", "transmission_color", "subsurface_color", "fuzz_color", *(("specular_color",) if terms.get("base_metalness", 0.0) != 1.0 else ()))
    usual = partial(usual_value, bpy.types.ShaderNodeBsdfOpenPBR)
    return terms | {name: broadcast(simplified(vector_math("MULTIPLY", terms.get(name, usual(name)), tint)), bpy.types.NodeSocketColor) for name in names}


def _layered(top: Input, base: Input, told: Told, /) -> Input:
    """Lays a fiber or a clear highlight over a surface as its fuzz, its own highlight or its coat."""
    weight, lobe = (top.inputs[0][1], top.inputs[-1][1]) if isinstance(top, Expr) and top.kind is bpy.types.ShaderNodeMixShader and len(top.inputs) == 2 else (1.0, top)
    held = {openpbr_term(str(name)): term for name, term in lobe.inputs} if isinstance(lobe, Expr) and lobe.kind is bpy.types.ShaderNodeBsdfOpenPBR else {}
    if top is None or base is None:
        return base if top is None else top
    if held.get("base_metalness") == 1.0 and isinstance(facing := held["base_color"], tuple):
        if facing[1] > _MIRROR:
            return top
        told("how much its upper layer reflects toward the edge", "OpenPBR takes an index of refraction")
        held |= {"base_weight": 0.0, "specular_color": _WHITE, "specular_ior": index_of_refraction(facing[1])}
    if held.get("base_weight") != 0.0:
        told("the light its upper layer keeps from the lower one", "Blender adds shaders at full strength")
        return _sum(top, base)

    def laid(terms: dict[str, Input], /) -> Mapping[str, Input]:
        if held.get("fuzz_weight", 0.0) != 0.0:
            return terms | {name: term for name, term in held.items() if name.startswith("fuzz_")} | {"fuzz_weight": weight}
        shine = {name: term for name, term in held.items() if name.startswith(("specular_", "thin_film_", "geometry_"))} | {"specular_weight": weight}
        if terms.get("specular_weight") == 0.0 and terms.get("transmission_weight", 0.0) == 0.0:
            return terms | shine
        names = {"specular_weight": "coat_weight", "specular_color": "coat_color", "geometry_normal": "geometry_coat_normal", "geometry_tangent": "geometry_coat_tangent"}
        coat = {names.get(name, name.replace("specular_", "coat_")): term for name, term in shine.items() if not name.startswith("thin_film_")}
        return terms | coat | {"coat_darkening": 0.0}

    return _changed(base, laid)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
