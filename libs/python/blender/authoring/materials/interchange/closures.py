"""Write Blender shaders as MaterialX closures, and read MaterialX closures back as Blender shaders."""

from collections.abc import Callable, Mapping
from functools import cache, partial, reduce
from itertools import starmap
from math import tau
from types import MappingProxyType
from typing import Final

import bpy
from MaterialX import PyMaterialXCore
from MaterialX.PyMaterialXCore import BSDF_TYPE_STRING, DISPLACEMENT_SHADER_TYPE_STRING, Document, EDF_TYPE_STRING, Node, SURFACE_SHADER_TYPE_STRING, VDF_TYPE_STRING, VOLUME_SHADER_TYPE_STRING
import msgspec
from msgspec import Struct
import numpy

from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.values import Value
from rasm.materials.interchange.models import MODELS
from rasm.materials.interchange.trees import LiveTree
from rasm.materials.interchange.values import converted, Frame, frame_axis, InexpressibleError, Inputs, packed, PortValue, remember, Scene, Widths
from rasm.materials.surfaces.anisotropy import geometry_normal
from rasm.materials.surfaces.closures import Bsdf, openpbr_role, openpbr_term, principled_openpbr, stock_default, stretch_gain
from rasm.materials.surfaces.inputs import arithmetic, product
from rasm.materials.surfaces.normals import displacement
from rasm.nodes.expressions.values import broadcast, Expr, Input, vector_math, vector_rotate
from rasm.records.faults import Fault, Faults
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materialx.documents import length_units
from rasm.textures.materialx.networks import Network, Operand
from rasm.textures.materialx.surfaces import OPENPBR, OPENPBR_LENGTHS

# --- [TYPES] ----------------------------------------------------------------------------


class Lobe(Struct, frozen=True, kw_only=True):
    """A Blender shader node and the MaterialX closure that scatters light the same way.

    Attributes:
        kind: Blender node class.
        category: MaterialX node category.
        ports: Blender input behind each MaterialX input.
        members: Settings of the Blender node that select this closure.
        fixed: MaterialX inputs the node holds at one value.
        plain: Inputs that hold numbers in the place of colors.
        differs: What a renderer shows differently, empty where both agree.
    """

    kind: type[bpy.types.Node]
    category: str
    ports: Mapping[str, str]
    members: Mapping[str, Value] = MappingProxyType({})
    fixed: Mapping[str, bool | float | str | tuple[float, ...]] = MappingProxyType({})
    plain: frozenset[str] = frozenset()
    differs: str = ""


class Shading(Struct, frozen=True):
    """What a shader scatters and emits, or the surface shader that holds all of it."""

    bsdf: Node | None = None
    edf: Node | None = None
    whole: Node | None = None


# --- [VALUES] ---------------------------------------------------------------------------

_FILM: Final[Mapping[str, str]] = MappingProxyType({"thinfilm_thickness": "Thin Film Thickness", "thinfilm_ior": "Thin Film IOR"})
_WHITE: Final = (1.0, 1.0, 1.0)
_BLACK: Final = (0.0, 0.0, 0.0)
_WHOLE: Final[Mapping[type[bpy.types.Node], Bsdf]] = MappingProxyType({kind: kind for kind in (bpy.types.ShaderNodeBsdfPrincipled, bpy.types.ShaderNodeBsdfOpenPBR)})

LOBES: Final = (
    Lobe(kind=bpy.types.ShaderNodeBsdfDiffuse, category="oren_nayar_diffuse_bsdf", ports={"color": "Color", "roughness": "Roughness", "normal": "Normal"}, fixed={"energy_compensation": True}),
    Lobe(kind=bpy.types.ShaderNodeBsdfTranslucent, category="translucent_bsdf", ports={"color": "Color", "normal": "Normal"}),
    Lobe(
        kind=bpy.types.ShaderNodeBsdfSheen,
        category="sheen_bsdf",
        ports={"color": "Color", "roughness": "Roughness", "normal": "Normal"},
        members={"distribution": "MICROFIBER"},
        fixed={"mode": "zeltner"},
    ),
    Lobe(
        kind=bpy.types.ShaderNodeBsdfSheen,
        category="sheen_bsdf",
        ports={"color": "Color", "roughness": "Roughness", "normal": "Normal"},
        members={"distribution": "ASHIKHMIN"},
        fixed={"mode": "conty_kulla"},
        differs="MaterialX has another velvet, brighter toward the edge",
    ),
    Lobe(kind=bpy.types.ShaderNodeBsdfGlass, category="dielectric_bsdf", ports={"tint": "Color", "ior": "IOR", "normal": "Normal", **_FILM}, fixed={"scatter_mode": "RT"}),
    Lobe(
        kind=bpy.types.ShaderNodeBsdfRefraction,
        category="dielectric_bsdf",
        ports={"tint": "Color", "ior": "IOR", "normal": "Normal"},
        fixed={"scatter_mode": "T"},
        differs="MaterialX takes what the surface reflects off the light that passes",
    ),
    Lobe(kind=bpy.types.ShaderNodeBsdfAnisotropic, category="generalized_schlick_bsdf", ports={"color0": "Color", "color90": "Color", "normal": "Normal"}, fixed={"color82": _WHITE}),
    Lobe(
        kind=bpy.types.ShaderNodeBsdfMetallic,
        category="conductor_bsdf",
        ports={"ior": "IOR", "extinction": "Extinction", "normal": "Normal", **_FILM},
        members={"fresnel_type": "PHYSICAL_CONDUCTOR"},
        plain=frozenset(("ior", "extinction")),
    ),
    Lobe(
        kind=bpy.types.ShaderNodeBsdfMetallic,
        category="generalized_schlick_bsdf",
        ports={"color0": "Base Color", "color82": "Edge Tint", "normal": "Normal", **_FILM},
        members={"fresnel_type": "F82"},
        fixed={"color90": _WHITE, "exponent": 5.0},
    ),
)
"""Shaders of one lobe, those of one MaterialX category tried in order when reading."""

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WRITING]


def shader_writer(
    document: Document, live: LiveTree, frame: Frame, lost: Callable[[Faults], None], value: Callable[[Input, str], Operand | None], /
) -> tuple[Callable[[Expr], Node], Callable[[Expr], Node], Callable[[Expr], Node]]:
    """Returns functions that write what a material shows on its surface, in its volume and as displacement.

    Args:
        document: Document taking the nodes.
        live: Terms of the material.
        frame: Scene and object the material is read on.
        lost: Takes what MaterialX could not hold.
        value: Writes a term as a MaterialX type.
    """
    network = Network(document)
    whole = network.definition(OPENPBR, SURFACE_SHADER_TYPE_STRING)

    reach_gain = frame.meters_per_unit / (1.0 if frame.scene_meters is None else frame.scene_meters)

    def measured(port: PyMaterialXCore.Input, /) -> None:
        """States a length in meters, where the receiving scene has no unit of its own."""
        if frame.scene_meters is None:
            port.setUnitType("distance")
            port.setUnit("meter")

    def place(expr: Expr, /) -> str:
        return live.places.get(expr.occurrence, rna_definition(expr.kind).name)

    def told(expr: Expr, member: str, cause: str, /, *, reason: TextureReason = TextureReason.APPROXIMATED) -> None:
        lost(Fault.of(reason, place(expr), cause, member=member))

    def node(category: str, kind: str, name: str = "", /, **inputs: Operand | None) -> Node:
        return network.node(category, kind, name, **{key: held for key, held in inputs.items() if held is not None})

    def label(expr: Expr, /) -> str:
        return place(expr).rpartition(" > ")[2]

    def times(first: Operand | None, second: Operand | None, kind: str, /) -> Operand | None:
        """Multiplies a color or vector by a number, as one value where both are."""
        match first, second:
            case (None, _) | (_, None | 1.0):
                return first
            case tuple(lanes), float(factor):
                return tuple(lane * factor for lane in lanes)
            case _:
                return node("multiply", kind, in1=first, in2=second)

    def bright(color: Input, strength: Input, /) -> Operand | None:
        """Writes a color and its strength apart, so both stay to be set."""
        held, gain = value(color, "color3"), value(strength, "float")
        return held if gain == 1.0 else node("multiply", "color3", "strength", in1=held, in2=gain)

    def weighed(share: Input, /) -> Operand | None:
        """Writes a share within its limits."""
        return min(max(float(share), 0.0), 1.0) if isinstance(share, int | float) else node("clamp", "float", "share", **{"in": value(share, "float")})

    def optional(expr: Expr, term: Input, kind: str, member: str, /) -> Operand | None:
        """Writes a term the closure also stands without."""
        try:
            return value(term, kind)
        except InexpressibleError as cause:
            told(expr, member, str(cause.args[-1]))
            return None

    def axis(expr: Expr, tangent: Input, turns: Input, normal: Input, /) -> Operand | None:
        """Writes the direction a highlight stretches along, around the object where nothing states one."""
        along = Expr.of(bpy.types.ShaderNodeTangent, socket_type=bpy.types.NodeSocketVector, members={"direction_type": "RADIAL", "axis": "Z", "uv_map": ""}) if tangent is None else tangent
        turned = along if turns == 0.0 else vector_rotate(along, product(turns, tau), geometry_normal() if normal is None else normal)
        return optional(expr, turned, "vector3", "the direction its highlight stretches along")

    def widths(expr: Expr, terms: Mapping[str, Input], /) -> dict[str, Operand | None]:
        """Writes the two widths of a highlight and the direction of the wider one."""
        roughness, amount, turns = starmap(terms.get, (("Roughness", 0.0), ("Anisotropy", 0.0), ("Rotation", 0.0)))
        if amount == 0.0:
            return {"roughness": (roughness**2, roughness**2) if isinstance(roughness, float) else node("roughness_anisotropy", "vector2", label(expr), roughness=value(roughness, "float"))}
        if expr.kind is bpy.types.ShaderNodeBsdfMetallic:
            stretch, turned = product(amount, 0.9), turns
        else:
            narrow = arithmetic("SUBTRACT", 1.0, arithmetic("ABSOLUTE", amount))
            stretch, turned = arithmetic("SUBTRACT", 1.0, product(narrow, narrow)), arithmetic("ADD", turns, product(arithmetic("GREATER_THAN", amount, 0.0), 0.25))
        return {
            "roughness": node("roughness_anisotropy", "vector2", label(expr), roughness=value(roughness, "float"), anisotropy=value(stretch, "float")),
            "tangent": axis(expr, terms.get("Tangent"), turned, terms.get("Normal")),
        }

    def lobe(expr: Expr, row: Lobe, terms: Mapping[str, Input], /) -> Node:
        """Writes a shader node that scatters one lobe."""
        if row.differs:
            told(expr, "its look", row.differs)
        if expr.members.get("distribution") in {"ASHIKHMIN_SHIRLEY", "BECKMANN"}:
            told(expr, "the shape of its highlight", "MaterialX spreads a highlight by GGX")
        definition = network.definition(row.category, BSDF_TYPE_STRING)
        kinds = {port.getName(): port.getType() for port in definition.getActiveInputs()}
        stated = {port: value(terms[socket], "vector3" if port in row.plain else kinds[port]) for port, socket in row.ports.items() if terms.get(socket) is not None}
        given = {port: converted(network, held, kinds[port]) if port in row.plain and isinstance(held, Node | PyMaterialXCore.Input) else held for port, held in stated.items()}
        brushed = widths(expr, terms) if kinds.get("roughness") == "vector2" else {}
        made = node(row.category, BSDF_TYPE_STRING, label(expr), **given, **brushed, **row.fixed)
        for port in row.plain & stated.keys():
            network.stated(made, port).setColorSpace("none")
        remember(made, expr.members, ("distribution",))
        return made

    def scattered_below(expr: Expr, terms: Mapping[str, Input], /) -> Node:
        """Writes light that enters and leaves elsewhere."""
        for name, usual in (("IOR", 1.4), ("Roughness", 1.0)):
            if terms.get(name, usual) != stock_default(bpy.types.ShaderNodeSubsurfaceScattering, name):
                told(expr, f"its {name}", "MaterialX lets light into a scattering body evenly")
        scale = value(product(terms["Scale"], reach_gain), "float")
        reach = node("multiply", "vector3", "reach", in1=value(terms["Radius"], "vector3"), in2=scale)
        made = node(
            "subsurface_bsdf",
            BSDF_TYPE_STRING,
            label(expr),
            color=value(terms["Color"], "color3"),
            radius=converted(network, reach, "color3"),
            anisotropy=value(terms["Anisotropy"], "float"),
            normal=value(terms.get("Normal"), "vector3"),
        )
        measured(network.stated(made, "radius"))
        remember(made, expr.members, ("falloff",))
        return made

    def complete(expr: Expr, /, *, share: Input = 1.0, glow: tuple[Input, Input] | None = None) -> Node:
        """Writes a Principled or OpenPBR shader, letting light past it by a share and adding what an emission next to it gives off."""
        native = {str(name): term for name, term in expr.inputs}
        principled = expr.kind is bpy.types.ShaderNodeBsdfPrincipled
        terms = principled_openpbr(native) if principled else {openpbr_term(name): term for name, term in native.items()}
        dark = glow is not None and terms.get("emission_luminance") in {None, 0.0}
        lit = terms | {"emission_color": glow[0], "emission_luminance": glow[1]} if glow is not None and dark else terms
        read = {port.getName(): lit.get(port.getName()) for port in whole.getActiveInputs()}
        if principled:
            _tell_principled(partial(told, expr), native, expr.members)
        added = None if glow is None or dark else glow
        if glow is not None and any(read[name] not in {None, 0.0} for name in ("coat_weight", "fuzz_weight")):
            told(expr, "the light added to it", "OpenPBR sends all light through the coat and the fuzz")
        made = network.graph.addNode(OPENPBR, network.graph.createValidChildName(label(expr)), SURFACE_SHADER_TYPE_STRING)
        units = length_units()
        for name, term in read.items():
            port, unit = whole.getActiveInput(name), OPENPBR_LENGTHS.get(name)
            match name, term:
                case "emission_color", _ if added is not None:
                    held = node("add", "color3", "light", in1=bright(term, read["emission_luminance"]), in2=bright(*added))
                case "emission_luminance", _ if added is not None:
                    held = frame.white_luminance
                case "geometry_opacity", _:
                    held = value(product(1.0 if term is None else term, share), "float")
                case "geometry_tangent", _:
                    turns = native.get("Anisotropic Rotation", 0.0) if principled else 0.0
                    held = axis(expr, term, turns, read["geometry_normal"]) if read["specular_roughness_anisotropy"] not in {None, 0.0} else None
                case "geometry_coat_tangent", _:
                    held = axis(expr, term, 0.0, read["geometry_coat_normal"]) if read["coat_roughness_anisotropy"] not in {None, 0.0} else None
                case _, None:
                    held = None
                case "emission_luminance", _:
                    held = value(product(term, frame.white_luminance), "float")
                case "geometry_normal" | "geometry_coat_normal", _:
                    held = optional(expr, term, "vector3", f"its {name.removeprefix('geometry_').replace('_', ' ')}")
                case "transmission_depth" | "subsurface_radius", _:
                    held = value(product(term, frame.meters_per_unit / units[str(unit)]), "float")
                case _:
                    held = value(term, port.getType())
            if held is None or (not isinstance(held, Node | PyMaterialXCore.Input) and _is_default(port, held)):
                continue
            connected = network.connect(made, port, held)
            if unit is not None:
                connected.setUnitType("distance")
                connected.setUnit(unit)
        made.setAttribute("blender_node", rna_definition(expr.kind).identifier)
        remember(made, expr.members, ("distribution", "subsurface_method"))
        return made

    def clear(color: Input, name: str, /) -> Node:
        """Writes a surface light passes straight through."""
        if _is_white(color):
            return node("surface", SURFACE_SHADER_TYPE_STRING, name, opacity=0.0)
        return node("surface_unlit", SURFACE_SHADER_TYPE_STRING, name, emission=0.0, transmission=1.0, transmission_color=value(color, "color3"))

    def realized(held: Shading, /) -> Node:
        return held.whole if held.whole is not None else node("surface", SURFACE_SHADER_TYPE_STRING, bsdf=held.bsdf, edf=held.edf)

    def emitted(expr: Expr, terms: Mapping[str, Input], /) -> Node:
        return node("uniform_edf", EDF_TYPE_STRING, label(expr), color=bright(terms["Color"], terms["Strength"]))

    def blended(below: Node | None, above: Node | None, kind: str, weight: Operand, name: str, /) -> Node | None:
        match below, above:
            case None, None:
                return None
            case None, Node():
                return node("multiply", kind, name, in1=above, in2=weight)
            case Node(), None:
                return node("multiply", kind, name, in1=below, in2=rest(weight))
            case _:
                return node("mix", kind, name, fg=above, bg=below, mix=weight)

    def rest(weight: Operand, /) -> Operand:
        return 1.0 - weight if isinstance(weight, float) else node("subtract", "float", in1=1.0, in2=weight)

    def faded(term: Input, share: Input, name: str, /) -> Shading:
        """Writes a shader light passes beside, as the opacity of its surface."""
        if isinstance(term, Expr) and term.kind in _WHOLE:
            return Shading(whole=complete(term, share=share))
        held = shaded(term)
        if held.whole is not None:
            return Shading(whole=node("mix", SURFACE_SHADER_TYPE_STRING, name, fg=held.whole, bg=clear(_WHITE, "clear"), mix=weighed(share)))
        return Shading(whole=node("surface", SURFACE_SHADER_TYPE_STRING, name, bsdf=held.bsdf, edf=held.edf, opacity=weighed(share)))

    def mixed(expr: Expr, factor: Input, below: Input, above: Input, /) -> Shading:
        """Writes two shaders side by side on the same surface."""
        if isinstance(factor, int | float) and not 0.0 < factor < 1.0:
            return shaded(above if factor >= 1.0 else below)
        match below, above:
            case Expr() as passed, _ if _is_clear(passed):
                return faded(above, factor, label(expr))
            case _, Expr() as passed if _is_clear(passed):
                return faded(below, arithmetic("SUBTRACT", 1.0, factor), label(expr))
            case _:
                weight, back, front = weighed(factor), shaded(below), shaded(above)
        if back.whole is None and front.whole is None:
            return Shading(blended(back.bsdf, front.bsdf, BSDF_TYPE_STRING, weight, label(expr)), blended(back.edf, front.edf, EDF_TYPE_STRING, weight, label(expr)))
        return Shading(whole=node("mix", SURFACE_SHADER_TYPE_STRING, label(expr), fg=realized(front), bg=realized(back), mix=weight))

    def summed(expr: Expr, first: Input, second: Input, /) -> Shading:
        """Writes two shaders on top of each other, both at full strength."""
        pair = tuple(term for term in (first, second) if isinstance(term, Expr))
        if len(pair) < 2:
            return shaded(pair[0]) if pair else Shading()
        glowing = tuple(term for term in pair if term.kind is bpy.types.ShaderNodeEmission)
        others = tuple(term for term in pair if term not in glowing)
        match glowing, others:
            case (glow,), (other,) if other.kind in _WHOLE:
                return Shading(whole=complete(other, glow=_row(glow)[:2]))
            case (glow,), (other,) if other.kind is bpy.types.ShaderNodeBsdfTransparent:
                (color, strength, *_), (tint, *_) = _row(glow), _row(other)
                made = node(
                    "surface_unlit",
                    SURFACE_SHADER_TYPE_STRING,
                    label(expr),
                    emission=value(product(strength, 2.0), "float"),
                    emission_color=value(color, "color3"),
                    transmission=0.5,
                    transmission_color=times(value(tint, "color3"), 2.0, "color3"),
                )
                return Shading(whole=made)
            case _:
                held = tuple(map(shaded, pair))
        if any(part.whole is not None for part in held):
            kept = next(index for index, part in enumerate(held) if part.whole is not None)
            told(expr, place(pair[1 - kept]), "MaterialX adds nothing to a surface that is complete", reason=TextureReason.OMITTED)
            return held[kept]
        (scattered, glows) = (tuple(getattr(part, lane) for part in held if getattr(part, lane) is not None) for lane in ("bsdf", "edf"))
        add = {BSDF_TYPE_STRING: scattered, EDF_TYPE_STRING: glows}
        sums = {kind: reduce(lambda left, right, kind=kind: node("add", kind, label(expr), in1=left, in2=right), parts) if parts else None for kind, parts in add.items()}
        return Shading(sums[BSDF_TYPE_STRING], sums[EDF_TYPE_STRING])

    def shaded(term: Input, /) -> Shading:
        """Writes any shader input, a color linked into one giving off light."""
        match term:
            case Expr(socket_type=bpy.types.NodeSocketShader):
                return shader(term.occurrence)
            case Expr():
                return Shading(edf=node("uniform_edf", EDF_TYPE_STRING, color=value(term, "color3")))
            case _:
                return Shading()

    @cache
    def shader(expr: Expr, /) -> Shading:
        terms, row = {str(name): term for name, term in expr.inputs}, _row(expr)
        match expr.kind:
            case kind if kind in _WHOLE:
                return Shading(whole=complete(expr))
            case bpy.types.ShaderNodeEmission:
                return Shading(edf=emitted(expr, terms))
            case bpy.types.ShaderNodeBsdfTransparent:
                return Shading(whole=clear(terms["Color"], label(expr)))
            case bpy.types.ShaderNodeMixShader:
                return mixed(expr, *row[:3])
            case bpy.types.ShaderNodeAddShader:
                return summed(expr, *row[:2])
            case bpy.types.ShaderNodeSubsurfaceScattering:
                return Shading(bsdf=scattered_below(expr, terms))
            case _ if (found := next((held for held in LOBES if held.kind is expr.kind and all(expr.members.get(name) == state for name, state in held.members.items())), None)) is not None:
                return Shading(bsdf=lobe(expr, found, terms))
            case _:
                told(expr, "all it shades", f"MaterialX has no closure like {rna_definition(expr.kind).name}", reason=TextureReason.OMITTED)
                return Shading()

    def surface(term: Expr, /) -> Node:
        """Writes the surface of a material.

        Returns:
            Its surface shader.

        Raises:
            InexpressibleError: No part of it has a MaterialX closure.
        """
        held = shaded(term)
        if held == Shading():
            raise InexpressibleError(place(term), "MaterialX has no closure for any part of this surface")
        return realized(held)

    # --- [VOLUMES]

    def rate(color: Input, density: Input, /, *, absorbed: bool = False) -> Operand:
        """Writes the share of light a color takes in each meter, or all it does not hold."""
        lanes = value(color, "color3")
        held = (tuple(1.0 - lane for lane in lanes) if isinstance(lanes, tuple) else node("subtract", "color3", in1=_WHITE, in2=lanes)) if absorbed else lanes
        scaled = times(held, value(product(density, 1.0 / frame.meters_per_unit), "float"), "color3")
        return scaled if isinstance(scaled, tuple) else node("convert", "vector3", **{"in": scaled})

    def medium(expr: Expr, name: str, absorption: Operand, scattering: Operand, anisotropy: Input, /) -> Node:
        if scattering == _BLACK:
            return node("absorption_vdf", VDF_TYPE_STRING, name, absorption=absorption)
        if (phase := expr.members.get("phase", "HENYEY_GREENSTEIN")) != "HENYEY_GREENSTEIN":
            told(expr, "how it sends light on", f"MaterialX scatters by Henyey and Greenstein, not {str(phase).replace('_', ' ').title()}")
        return node("anisotropic_vdf", VDF_TYPE_STRING, name, absorption=absorption, scattering=scattering, anisotropy=value(anisotropy, "float"))

    @cache
    def filling(expr: Expr, /) -> tuple[Node | None, Node | None]:
        """Writes what fills a volume and the light it gives off, by the meter."""
        terms, row = {str(name): term for name, term in expr.inputs}, _row(expr)
        read = terms.get
        shrunk = 1.0 / frame.meters_per_unit
        match expr.kind:
            case bpy.types.ShaderNodeVolumeAbsorption:
                return medium(expr, label(expr), rate(terms["Color"], terms["Density"], absorbed=True), _BLACK, 0.0), None
            case bpy.types.ShaderNodeVolumeScatter:
                return medium(expr, label(expr), _BLACK, rate(terms["Color"], terms["Density"]), terms["Anisotropy"]), None
            case bpy.types.ShaderNodeVolumeCoefficients:
                absorption, scattering, emission = (value(_scaled(read(f"{name} Coefficients", _BLACK), shrunk), "vector3") for name in ("Absorption", "Scatter", "Emission"))
                glow = None if emission == _BLACK else node("uniform_edf", EDF_TYPE_STRING, label(expr), color=emission if isinstance(emission, tuple) else converted(network, emission, "color3"))
                return medium(expr, label(expr), absorption, scattering, read("Anisotropy", 0.0)), glow
            case bpy.types.ShaderNodeVolumePrincipled:
                if read("Blackbody Intensity", 0.0) != 0.0:
                    told(expr, "the glow of its temperature", "MaterialX lights a volume by a color", reason=TextureReason.OMITTED)
                passed = value(terms["Absorption Color"], "color3")
                root = tuple(max(lane, 0.0) ** 0.5 for lane in passed) if isinstance(passed, tuple) else node("power", "color3", in1=passed, in2=0.5)
                held = tuple(1.0 - lane for lane in root) if isinstance(root, tuple) else node("subtract", "color3", in1=_WHITE, in2=root)
                taken = rate(terms["Color"], terms["Density"], absorbed=True)
                absorption = (
                    tuple(lane * share for lane, share in zip(taken, held, strict=True))
                    if isinstance(taken, tuple) and isinstance(held, tuple)
                    else node("multiply", "vector3", in1=taken, in2=held if isinstance(held, tuple) else converted(network, held, "vector3"))
                )
                glow = (
                    None
                    if read("Emission Strength", 0.0) == 0.0
                    else node("uniform_edf", EDF_TYPE_STRING, label(expr), color=bright(terms["Emission Color"], product(terms["Emission Strength"], shrunk)))
                )
                return medium(expr, label(expr), absorption, rate(terms["Color"], terms["Density"]), terms["Anisotropy"]), glow
            case bpy.types.ShaderNodeEmission:
                return None, node("uniform_edf", EDF_TYPE_STRING, label(expr), color=bright(terms["Color"], product(terms["Strength"], shrunk)))
            case bpy.types.ShaderNodeMixShader:
                weight = weighed(row[0])
                below, above = (filling(term.occurrence) if isinstance(term, Expr) else (None, None) for term in row[1:3])
                return tuple(blended(back, front, kind, weight, label(expr)) for back, front, kind in zip(below, above, (VDF_TYPE_STRING, EDF_TYPE_STRING), strict=True))
            case bpy.types.ShaderNodeAddShader:
                parts = tuple(filling(term.occurrence) for term in row[:2] if isinstance(term, Expr))
                lanes = ((kind, tuple(part[index] for part in parts if part[index] is not None)) for index, kind in enumerate((VDF_TYPE_STRING, EDF_TYPE_STRING)))
                return tuple(reduce(lambda left, right, kind=kind: node("add", kind, label(expr), in1=left, in2=right), held) if held else None for kind, held in lanes)
            case _:
                told(expr, "all it fills the volume with", f"MaterialX has no medium like {rna_definition(expr.kind).name}", reason=TextureReason.OMITTED)
                return None, None

    def volume(term: Expr, /) -> Node:
        """Writes the volume of a material.

        Returns:
            Its volume shader.

        Raises:
            InexpressibleError: No part of it has a MaterialX medium.
        """
        vdf, edf = filling(term.occurrence)
        if vdf is None and edf is None:
            raise InexpressibleError(place(term), "MaterialX has no medium for any part of this volume")
        return node("volume", VOLUME_SHADER_TYPE_STRING, label(term), vdf=vdf, edf=edf)

    # --- [DISPLACEMENT]

    def relief(term: Expr, /) -> Node:
        """Writes how far a surface moves."""
        terms = {str(name): held for name, held in term.inputs}
        space, scale = term.members.get("space", "OBJECT"), product(terms.get("Scale", 1.0), reach_gain)
        gain = product(scale, 1.0 / frame.world_scale) if space == "WORLD" else scale
        match term.kind:
            case bpy.types.ShaderNodeDisplacement:
                if terms.get("Normal") is not None:
                    told(term, "the direction it moves in", "MaterialX moves a surface by a height along its own normal")
                made = node(
                    "displacement", DISPLACEMENT_SHADER_TYPE_STRING, label(term), displacement=value(arithmetic("SUBTRACT", terms["Height"], terms["Midlevel"]), "float"), scale=value(gain, "float")
                )
            case bpy.types.ShaderNodeVectorDisplacement:
                offset = vector_math("SUBTRACT", terms["Vector"], terms["Midlevel"])
                if space == "TANGENT":
                    along, out, across = (node("extract", "float", **{"in": value(offset, "vector3")}, index=index) for index in range(3))
                    moved = node("combine3", "vector3", in1=along, in2=across, in3=out)
                else:
                    moved = framed(value(offset, "vector3"), str(space).lower())
                made = node("displacement", DISPLACEMENT_SHADER_TYPE_STRING, label(term), displacement=moved, scale=value(gain, "float"))
            case _:
                made = node("displacement", DISPLACEMENT_SHADER_TYPE_STRING, label(term), displacement=framed(value(term, "vector3"), "object"), scale=reach_gain)
        measured(network.stated(made, "displacement"))
        return made

    def framed(offset: Operand, space: str, /) -> Node:
        """Turns a move of the object or the world into the tangent frame MaterialX moves a surface in."""
        axes = {f"in{index}": node("dotproduct", "float", in1=offset, in2=node(name, "vector3", name, space=space)) for index, name in enumerate(("tangent", "bitangent", "normal"), 1)}
        return node("combine3", "vector3", **axes)

    return surface, volume, relief


def _tell_principled(told: Callable[[str, str], None], native: Mapping[str, Input], members: Mapping[object, Value], /) -> None:
    """Names what OpenPBR shades differently from a Principled BSDF with these inputs."""

    def used(*names: str) -> bool:
        return all(native.get(name, 0.0) != 0.0 for name in names)

    if native.get("Specular IOR Level", 0.5) != 0.5 and used("Transmission Weight"):
        told("how much its glass reflects", "OpenPBR changes what passes with what is reflected, and the metal beside it")
    if used("Coat Weight"):
        told("the highlight under its coat", "OpenPBR bends light at the coat and lets a rough coat spread the highlight below")
    if used("Subsurface Weight") and members.get("subsurface_method") == "RANDOM_WALK_SKIN":
        told("how light enters its skin", "OpenPBR has no index of refraction for what scatters below")


def _row(expr: Expr, /) -> tuple[Input, ...]:
    return tuple(term for _, term in expr.inputs)


def _is_white(color: Input, /) -> bool:
    return isinstance(color, tuple) and all(lane == 1.0 for lane in color[:3])


def _is_clear(expr: Expr, /) -> bool:
    return expr.kind is bpy.types.ShaderNodeBsdfTransparent and _is_white(_row(expr)[0])


def _is_default(port: PyMaterialXCore.Input, held: Operand, /) -> bool:
    usual = port.getValue()
    return usual is not None and not isinstance(held, str) and numpy.allclose(numpy.asarray(usual, dtype=numpy.float64), numpy.asarray(held, dtype=numpy.float64), atol=1e-7)


def _scaled(term: Input, factor: float, /) -> Input:
    match term:
        case _ if factor == 1.0:
            return term
        case tuple():
            return tuple(float(lane) * factor for lane in term)
        case _:
            return vector_math("SCALE", term, factor)


# --- [READING]


def read_closure(scene: Scene, category: str, kind: str, inputs: Inputs, node: Node, /) -> Input:
    """Places the Blender shader of a MaterialX closure.

    Returns:
        The shader, `None` for a closure that shades nothing.

    Raises:
        MaterialXError: Blender has no shader like it.
    """
    terms = {name: held.term for name, held in inputs.items() if not isinstance(held.value, Widths)}
    match category:
        case "dot":
            return terms["in"]
        case "mix" | "add" | "multiply" | "layer" if kind == DISPLACEMENT_SHADER_TYPE_STRING:
            raise MaterialXError(node.getNamePath(), "Blender moves a surface by one displacement")
        case "mix":
            factor = terms["mix"]
            return _shares(factor, terms["bg"], terms["fg"])
        case "add":
            return _sum(terms["in1"], terms["in2"])
        case "multiply":
            return _dimmed(terms["in1"], terms["in2"], partial(_told, scene, node))
        case "convert":
            return _emission(terms["in"])
        case _ if category in MODELS:
            return read_model(scene, category, inputs, node)
        case _ if (reader := CLOSURE_READERS.get(category)) is not None:
            return reader(scene, inputs, node)
        case _:
            return read_lobe(scene, category, inputs, node)


def read_model(scene: Scene, category: str, inputs: Inputs, node: Node, /) -> Expr:
    """Places Blender's OpenPBR node for a complete surface model, or the Principled one it was written from."""
    terms = {name: term for name, term in MODELS[category](scene, inputs, partial(_told, scene, node)).items() if term is not None}
    if terms.get("specular_roughness_anisotropy") not in {None, 0.0}:
        terms = {"geometry_tangent": frame_axis("tangent"), **terms}
    if terms.get("coat_roughness_anisotropy") not in {None, 0.0}:
        terms = {"geometry_coat_tangent": frame_axis("tangent"), **terms}
    members = _remembered(node)
    if node.getAttribute("blender_node") == rna_definition(bpy.types.ShaderNodeBsdfPrincipled).identifier and (native := principled_inputs(terms)) is not None:
        return Expr(kind=bpy.types.ShaderNodeBsdfPrincipled, inputs=tuple(native.items()), members=members, socket="BSDF", socket_type=bpy.types.NodeSocketShader)
    return Expr(kind=bpy.types.ShaderNodeBsdfOpenPBR, inputs=tuple((openpbr_role(name), term) for name, term in terms.items()), socket="BSDF", socket_type=bpy.types.NodeSocketShader)


def principled_inputs(terms: Mapping[str, Input], /) -> dict[str, Input] | None:
    """Restates OpenPBR terms as the inputs of a Principled BSDF, or nothing where they no longer fit one."""
    color, stretch = terms["base_color"], terms["specular_roughness_anisotropy"]
    held = terms["transmission_weight"] == 0.0 or (_key(terms["transmission_color"]) == _key(color) and terms["transmission_depth"] == 0.0)
    below = terms["subsurface_weight"] == 0.0 or _key(terms["subsurface_color"]) == _key(color)
    if not (held and below and terms["base_weight"] == 1.0 and (terms["coat_weight"] == 0.0 or (terms["coat_darkening"] == 0.0 and terms["coat_roughness_anisotropy"] == 0.0))):
        return None
    amount = undone(stretch, 0.9)
    tangent, turns = _unturned(terms.get("geometry_tangent"))
    coat_normal = terms.get("geometry_coat_normal")
    thick = undone(terms["thin_film_thickness"], 0.001) if terms["thin_film_weight"] != 0.0 else 0.0
    named = {
        "Base Color": color,
        "Metallic": terms["base_metalness"],
        "Diffuse Roughness": terms["base_diffuse_roughness"],
        "Roughness": undone(terms["specular_roughness"], stretch_gain(stretch)),
        "IOR": terms["specular_ior"],
        "Specular IOR Level": undone(terms["specular_weight"], 2.0),
        "Specular Tint": terms["specular_color"],
        "Anisotropic": amount,
        "Anisotropic Rotation": turns,
        "Tangent": tangent,
        "Alpha": terms["geometry_opacity"],
        "Thin Wall": terms["geometry_thin_walled"],
        "Normal": terms.get("geometry_normal"),
        "Subsurface Weight": terms["subsurface_weight"],
        "Subsurface Radius": broadcast(terms["subsurface_radius_scale"], bpy.types.NodeSocketVector),
        "Subsurface Scale": terms["subsurface_radius"],
        "Subsurface Anisotropy": terms["subsurface_scatter_anisotropy"],
        "Transmission Weight": terms["transmission_weight"],
        "Transmission Dispersion Scale": terms["transmission_dispersion_scale"],
        "Transmission Dispersion Abbe Number": terms["transmission_dispersion_abbe_number"],
        "Coat Weight": terms["coat_weight"],
        "Coat Roughness": terms["coat_roughness"],
        "Coat IOR": terms["coat_ior"],
        "Coat Tint": terms["coat_color"],
        "Coat Normal": None if _key(coat_normal) == _key(terms.get("geometry_normal")) else coat_normal,
        "Sheen Weight": terms["fuzz_weight"],
        "Sheen Roughness": terms["fuzz_roughness"],
        "Sheen Tint": terms["fuzz_color"],
        "Emission Color": terms["emission_color"],
        "Emission Strength": terms["emission_luminance"],
        "Thin Film Thickness": thick,
        "Thin Film IOR": terms["thin_film_ior"],
    }
    return {name: term for name, term in named.items() if term is not None}


def read_lobe(scene: Scene, category: str, inputs: Inputs, node: Node, /) -> Input:
    """Places the shader node of a closure with one lobe, mixed in by the weight it states."""
    told, terms = partial(_told, scene, node), {name: held.term for name, held in inputs.items() if not isinstance(held.value, Widths)}
    mode = terms.get("scatter_mode", "R")

    def stated(row: Lobe, /) -> bool:
        """Whether the inputs state what the Blender node holds fixed."""
        twins = {socket: {port for port, held in row.ports.items() if held == socket} for socket in row.ports.values()}
        fixed = all(_alike(terms.get(name), value) for name, value in row.fixed.items() if name != "energy_compensation")
        return row.category == category and fixed and all(len({_key(terms[port]) for port in ports}) == 1 for ports in twins.values()) and mode in {"R", row.fixed.get("scatter_mode")}

    match next((row for row in LOBES if stated(row)), None):
        case Lobe() as row:
            made = _placed(row, inputs, node)
        case _ if category == "dielectric_bsdf":
            made = _reflected(inputs, terms["ior"], node)
        case _ if category == "generalized_schlick_bsdf" and mode == "R":
            told("how it brightens toward the edge", "Blender takes the color facing you and near the edge, and white at the edge itself")
            made = _placed(next(row for row in LOBES if row.category == category and row.kind is bpy.types.ShaderNodeBsdfMetallic), inputs, node)
        case _ if category == "generalized_schlick_bsdf":
            told("its reflectance", "Blender's glass takes an index of refraction")
            root = arithmetic("SQRT", inputs["color0"].channel(0))
            glass = {**inputs, "tint": PortValue((1.0, 1.0, 1.0, 1.0)), "ior": PortValue(arithmetic("DIVIDE", arithmetic("ADD", 1.0, root), arithmetic("SUBTRACT", 1.0, root)))}
            made = _placed(next(row for row in LOBES if row.fixed.get("scatter_mode") == mode), glass, node)
        case _:
            raise MaterialXError(node.getNamePath(), "Blender has no shader like it", category)
    return _dimmed(made, terms.get("weight", 1.0), told)


def _placed(row: Lobe, inputs: Inputs, node: Node, /) -> Expr:
    """Places a shader node with its inputs, the width and turn of its highlight as Blender states them."""
    given = {socket: _film(inputs[port], port) for port, socket in row.ports.items() if port in inputs}
    shaped = given if "roughness" not in inputs or row.kind in {bpy.types.ShaderNodeBsdfDiffuse, bpy.types.ShaderNodeBsdfSheen} else {**given, **_brushed(row, inputs)}
    terms = {name: broadcast(term, bpy.types.NodeSocketVector) if name in {"IOR", "Extinction"} and isinstance(term, tuple) else term for name, term in shaped.items() if term is not None}
    return Expr(kind=row.kind, inputs=tuple(terms.items()), members={**row.members, **_remembered(node)}, socket="BSDF", socket_type=bpy.types.NodeSocketShader)


def _film(held: PortValue, port: str, /) -> Input:
    """Reads an input, a film in nanometers whatever unit it states."""
    return product(held.term, length_units()[held.unit] / length_units()["nanometer"]) if port == "thinfilm_thickness" and held.unit not in {"", "nanometer"} else held.term


def _brushed(row: Lobe, inputs: Inputs, /) -> dict[str, Input]:
    """Reads the widths of a highlight as roughness, anisotropy, tangent and turn."""
    match inputs["roughness"].value:
        case Widths(roughness, stretch):
            across: Input = 0.0
        case _:
            x, y = map(inputs["roughness"].channel, range(2))
            roughness = arithmetic("POWER", product(x, y), 0.25)
            wide = arithmetic("MAXIMUM", x, y)
            stretch = 0.0 if x == y else arithmetic("SUBTRACT", 1.0, arithmetic("DIVIDE", arithmetic("MINIMUM", x, y), wide))
            across = 0.0 if x == y else product(arithmetic("GREATER_THAN", y, x), 0.25)
    if stretch == 0.0 or row.kind is bpy.types.ShaderNodeBsdfRefraction:
        return {"Roughness": roughness}
    tangent, turns = _unturned(inputs["tangent"].term if "tangent" in inputs else None)
    along, turned = frame_axis("tangent") if tangent is None else tangent, arithmetic("ADD", turns, across)
    if row.kind is bpy.types.ShaderNodeBsdfMetallic:
        return {"Roughness": roughness, "Anisotropy": undone(stretch, 0.9), "Rotation": turned, "Tangent": along}
    narrowed = arithmetic("SUBTRACT", 1.0, arithmetic("SQRT", arithmetic("SUBTRACT", 1.0, stretch)))
    back = isinstance(turned, int | float) and turned >= 0.25
    return {"Roughness": roughness, "Anisotropy": narrowed if back else product(narrowed, -1.0), "Rotation": turned - 0.25 if back else turned, "Tangent": along}


def _reflected(inputs: Inputs, ior: Input, node: Node, /) -> Expr:
    """Places a glossy shader that shows as much as a dielectric reflects, for Blender has no node of its own for that."""
    glossy = next(row for row in LOBES if row.kind is bpy.types.ShaderNodeBsdfAnisotropic)
    return _shares(_fresnel(ior, inputs["normal"].term), None, _placed(glossy, {**inputs, "color0": inputs["tint"], "color90": inputs["tint"]}, node))


def _fresnel(ior: Input, normal: Input, /) -> Expr:
    held = (("IOR", ior), *((("Normal", normal),) if normal is not None else ()))
    return Expr(kind=bpy.types.ShaderNodeFresnel, inputs=held, socket="Fac", socket_type=bpy.types.NodeSocketFloat)


def _layered(scene: Scene, inputs: Inputs, node: Node, /) -> Input:
    """Reads a lobe over another, which Blender mixes by what the upper one reflects."""
    top, base, told = inputs["top"].term, inputs["base"].term, partial(_told, scene, node)
    if node.getInput("base") is not None and node.getInput("base").getType() == VDF_TYPE_STRING:
        told("the medium below its surface", "Blender fills a volume from its own output", reason=TextureReason.OMITTED)
        return top
    if not isinstance(top, Expr) or base is None:
        return top if base is None else base
    match top.kind, _row(top):
        case bpy.types.ShaderNodeMixShader, (share, None, above):
            return _shares(share, base, above)
        case bpy.types.ShaderNodeBsdfMetallic, (color, *_) if top.members.get("fresnel_type") == "F82":
            told("how much its upper layer reflects toward the edge", "Blender mixes shaders by an index of refraction")
            root = arithmetic("SQRT", PortValue(color).channel(1))
            index = arithmetic("DIVIDE", arithmetic("ADD", 1.0, root), arithmetic("SUBTRACT", 1.0, root))
            named = dict(top.inputs)
            return _shares(_fresnel(index, named.get("Normal")), base, top)
        case _:
            told("the light its upper layer keeps from the lower one", "Blender adds shaders at full strength")
            return _sum(top, base)


def _surface(_scene: Scene, inputs: Inputs, _node: Node, /) -> Input:
    """Adds what a surface emits to what it scatters, and lets light past it by its opacity."""
    held, opacity = _sum(inputs["bsdf"].term, inputs["edf"].term), inputs["opacity"].term
    return held if opacity == 1.0 else _shares(opacity, _transparent((1.0, 1.0, 1.0, 1.0)), held)


def _unlit(_scene: Scene, inputs: Inputs, _node: Node, /) -> Input:
    """Reads emission and tinted transparency behind one cutout."""
    transmission, opacity, tint, strength = (inputs[name].term for name in ("transmission", "opacity", "transmission_color", "emission"))
    emitted = None if transmission == 1.0 else _emission(inputs["emission_color"].term, product(arithmetic("SUBTRACT", 1.0, transmission), strength))
    passed = None if transmission == 0.0 else _transparent(_tinted(tint, transmission))
    held = _sum(emitted, passed)
    return held if opacity == 1.0 else _shares(opacity, _transparent((1.0, 1.0, 1.0, 1.0)), held)


def _medium(scene: Scene, inputs: Inputs, _node: Node, /) -> Expr:
    """Places a medium by what it absorbs and scatters along one Blender unit."""
    rates = {"Absorption Coefficients": inputs["absorption"].term, "Scatter Coefficients": inputs["scattering"].term if "scattering" in inputs else _BLACK}
    given = {name: _scaled(term, scene.meters_per_unit) for name, term in rates.items()} | ({"Anisotropy": inputs["anisotropy"].term} if "anisotropy" in inputs else {})
    return Expr(kind=bpy.types.ShaderNodeVolumeCoefficients, inputs=tuple(given.items()), members={"phase": "HENYEY_GREENSTEIN"}, socket="Volume", socket_type=bpy.types.NodeSocketShader)


def _volume(scene: Scene, inputs: Inputs, _node: Node, /) -> Input:
    """Adds the light a volume gives off along one Blender unit."""
    medium, glow = inputs["vdf"].term, _dimmed(inputs["edf"].term, scene.meters_per_unit, lambda *_: None)
    match medium, glow:
        case Expr(kind=bpy.types.ShaderNodeVolumeCoefficients), Expr(kind=bpy.types.ShaderNodeEmission, inputs=((_, color), (_, strength))):
            lit = tuple(lane * strength for lane in color[:3]) if isinstance(color, tuple) and isinstance(strength, int | float) else vector_math("SCALE", color, strength)
            return msgspec.structs.replace(medium, inputs=(*medium.inputs, ("Emission Coefficients", lit)))
        case _:
            return _sum(medium, glow)


def _below(scene: Scene, inputs: Inputs, node: Node, /) -> Input:
    """Places light that enters and leaves elsewhere, its reach and scale apart where the document keeps them so."""
    reach, scale = _parted(inputs["radius"].term)
    given = {
        "Color": inputs["color"].term,
        "Scale": product(1.0 if scale is None else scale, scene.distance(PortValue(1.0, unit=inputs["radius"].unit), scene.meters_per_unit)),
        "Radius": broadcast(reach, bpy.types.NodeSocketVector),
        "Anisotropy": inputs["anisotropy"].term,
        "Normal": inputs["normal"].term,
    }
    made = Expr(
        kind=bpy.types.ShaderNodeSubsurfaceScattering,
        inputs=tuple((name, term) for name, term in given.items() if term is not None),
        members=_remembered(node),
        socket="BSSRDF",
        socket_type=bpy.types.NodeSocketShader,
    )
    return _dimmed(made, inputs["weight"].term, partial(_told, scene, node))


def _directed(scene: Scene, inputs: Inputs, node: Node, /) -> Input:
    _told(scene, node, "the direction it sends light in", "Blender's emission leaves a surface evenly")
    return _emission(inputs["color"].term)


def _edged(scene: Scene, inputs: Inputs, node: Node, /) -> Input:
    facing, edge = (inputs[name].term for name in ("color0", "color90"))
    if not (_is_white(facing) and _is_white(edge)):
        _told(scene, node, "the light it gives off toward its edge", "Blender's emission leaves a surface evenly")
    return _dimmed(inputs["base"].term, facing, partial(_told, scene, node))


def _displaced(scene: Scene, inputs: Inputs, _node: Node, /) -> Expr:
    """Reads a move along the normal by a height, or in the tangent frame by a vector."""
    height, scale = inputs["displacement"], inputs["scale"].term
    unit = scene.distance(PortValue(1.0, unit=height.unit), scene.meters_per_unit)
    match height.term:
        case tuple() | Expr(socket_type=bpy.types.NodeSocketVector):
            along, across, out = map(height.channel, range(3))
            moved, middle = packed((along, out, across), color=False).term, 0.0
            match moved:
                case Expr(kind=bpy.types.ShaderNodeVectorMath, members=settings, inputs=((_, held), (_, (x, y, z)))) if settings["operation"] == "SUBTRACT" and x == y == z:
                    moved, middle = held, x
                case _:
                    pass
            return Expr(
                kind=bpy.types.ShaderNodeVectorDisplacement,
                inputs=(("Vector", moved), ("Midlevel", middle), ("Scale", product(scale, unit))),
                members={"space": "TANGENT"},
                socket="Displacement",
                socket_type=bpy.types.NodeSocketVector,
            )
        case Expr(kind=bpy.types.ShaderNodeMath, members=settings, inputs=((_, raised), (_, int() | float() as middle))) if settings.get("operation") == "SUBTRACT":
            return displacement(raised, scale=product(scale, unit), midlevel=middle)
        case raised:
            return displacement(raised, scale=product(scale, unit))


# --- [SHADERS]


def _told(scene: Scene, node: Node, member: str, cause: str, /, *, reason: TextureReason = TextureReason.APPROXIMATED) -> None:
    scene.lost(Fault.of(reason, node.getNamePath(), cause, member=member))


def _remembered(node: Node, /) -> dict[str, Value]:
    return msgspec.json.decode(node.getAttribute("blender_members") or "{}", type=dict[str, str])


def _transparent(color: Input, /) -> Expr:
    return Expr(kind=bpy.types.ShaderNodeBsdfTransparent, inputs=(("Color", color),), socket="BSDF", socket_type=bpy.types.NodeSocketShader)


def _emission(color: Input, strength: Input = None, /) -> Expr:
    """Places an emission, its strength apart from its color where the document keeps them so."""
    held, gain = _parted(color)
    total = gain if strength is None else strength if gain is None else product(gain, strength)
    given = (("Color", broadcast(held, bpy.types.NodeSocketColor)), ("Strength", 1.0 if total is None else total))
    return Expr(kind=bpy.types.ShaderNodeEmission, inputs=given, socket="Emission", socket_type=bpy.types.NodeSocketShader)


def _parted(term: Input, /) -> tuple[Input, Input]:
    """Splits a vector scaled by a number into both, which one MaterialX input holds as a product."""
    match term:
        case Expr(kind=bpy.types.ShaderNodeVectorMath, members=settings, inputs=((_, held), (_, scale), *_)) if settings.get("operation") == "SCALE":
            return held, scale
        case _:
            return term, None


def _shares(factor: Input, below: Input, above: Input, /) -> Input:
    """Mixes two shaders, which clamps the factor on its own."""
    held = factor
    match factor:
        case Expr(kind=bpy.types.ShaderNodeClamp, inputs=((_, inner), (_, 0.0), (_, 1.0))):
            held = inner
        case _:
            pass
    if isinstance(held, int | float) and not 0.0 < held < 1.0:
        return above if held >= 1.0 else below
    if below is None and above is None:
        return None
    return Expr.of(bpy.types.ShaderNodeMixShader, held, below, above, socket_type=bpy.types.NodeSocketShader)


def _sum(first: Input, second: Input, /) -> Input:
    match first, second:
        case None, _:
            return second
        case _, None:
            return first
        case _:
            return Expr.of(bpy.types.ShaderNodeAddShader, first, second, socket_type=bpy.types.NodeSocketShader)


def _tinted(color: Input, gain: Input, /) -> Input:
    """Multiplies a color by a color or a number."""
    match color, gain:
        case (_, 1.0) | (_, (1.0, 1.0, 1.0, _)):
            return color
        case (1.0, 1.0, 1.0, _), tuple():
            return gain
        case tuple(), tuple():
            return (*(lane * share for lane, share in zip(color[:3], gain[:3], strict=True)), 1.0)
        case tuple(), int() | float():
            return (*(lane * gain for lane in color[:3]), 1.0)
        case _, tuple() | Expr(socket_type=bpy.types.NodeSocketColor | bpy.types.NodeSocketVector):
            return vector_math("MULTIPLY", color, gain)
        case _:
            return vector_math("SCALE", color, gain)


def _dimmed(shader: Input, gain: Input, told: Callable[[str, str], None], /) -> Input:
    """Scales what a shader scatters or emits by a number, or lane by lane by a color."""
    match shader, gain:
        case (None, _) | (_, 1.0) | (_, (1.0, 1.0, 1.0, _)):
            return shader
        case Expr(kind=bpy.types.ShaderNodeEmission, inputs=((_, color), (_, strength))), int() | float() | Expr(socket_type=bpy.types.NodeSocketFloat):
            return _emission(color, product(strength, gain))
        case Expr(kind=bpy.types.ShaderNodeMixShader, inputs=((_, share), (_, None), (_, above))), int() | float() | Expr(socket_type=bpy.types.NodeSocketFloat):
            return _shares(product(share, gain), None, above)
        case _, int() | float() | Expr(socket_type=bpy.types.NodeSocketFloat):
            return _shares(gain, None, shader)
        case Expr(kind=bpy.types.ShaderNodeAddShader | bpy.types.ShaderNodeMixShader), _:
            inner = tuple((name, _dimmed(term, gain, told) if isinstance(term, Expr) and term.socket_type is bpy.types.NodeSocketShader else term) for name, term in shader.inputs)
            return msgspec.structs.replace(shader, inputs=inner)
        case _:
            named = dict(shader.inputs)
            slot = next((name for name in ("Color", "Base Color") if name in named), None)
            if slot is None or shader.kind in _WHOLE or shader.kind is bpy.types.ShaderNodeBsdfMetallic:
                told("the color it is multiplied by", "Blender tints a shader by its own color alone")
            return shader if slot is None else msgspec.structs.replace(shader, inputs=tuple({**named, slot: _tinted(named[slot], gain)}.items()))


def undone(term: Input, gain: Input, /) -> Input:
    """Divides a term by a gain, dropping the product that brought it in."""
    match term:
        case _ if gain == 1.0:
            return term
        case int() | float() if isinstance(gain, int | float):
            return term / gain
        case Expr(kind=bpy.types.ShaderNodeMath, members=settings, inputs=((_, held), (_, factor), *_)) if settings.get("operation") == "MULTIPLY" and _alike(factor, gain):
            return held
        case _:
            return arithmetic("DIVIDE", term, gain)


def _unturned(tangent: Input, /) -> tuple[Input, Input]:
    """Splits a tangent turned about the normal into the tangent and its turns."""
    match tangent:
        case Expr(kind=bpy.types.ShaderNodeVectorRotate, members=settings) if settings["rotation_type"] == "AXIS_ANGLE":
            named = dict(tangent.inputs)
            return named["Vector"], undone(named["Angle"], tau)
        case _:
            return tangent, 0.0


def _alike(term: Input, value: object, /) -> bool:
    match term, value:
        case tuple(), tuple():
            return numpy.allclose(term[:3], value[:3], atol=1e-6)
        case (int() | float(), int() | float()):
            return bool(numpy.isclose(term, value, rtol=1e-6))
        case _:
            return term is value or term == value


def _key(term: Input, /) -> object:
    """Tells one source from another, whatever output of it is read."""
    return (id(term.occurrence), term.socket) if isinstance(term, Expr) else term


# --- [COMPOSITION] ----------------------------------------------------------------------

CLOSURE_READERS: Final[Mapping[str, Callable[[Scene, Inputs, Node], Input]]] = MappingProxyType({
    "absorption_vdf": _medium,
    "anisotropic_vdf": _medium,
    "conical_edf": _directed,
    "displacement": _displaced,
    "generalized_schlick_edf": _edged,
    "layer": _layered,
    "measured_edf": _directed,
    "subsurface_bsdf": _below,
    "surface": _surface,
    "surface_unlit": _unlit,
    "uniform_edf": lambda _scene, inputs, _node: _emission(inputs["color"].term),
    "volume": _volume,
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
