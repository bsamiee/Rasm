"""Write what a Blender material shades as OpenPBR surfaces, volumes and displacement of MaterialX, and read any MaterialX shading back as Blender shaders."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import cache, partial, reduce
from itertools import starmap
from math import tau
from types import MappingProxyType
from typing import Final, TypeGuard

import bpy
from MaterialX.PyMaterialXCore import DISPLACEMENT_SHADER_TYPE_STRING, Document, EDF_TYPE_STRING, Node, PortElement, SURFACE_SHADER_TYPE_STRING, VDF_TYPE_STRING, VOLUME_SHADER_TYPE_STRING
from msgspec.structs import replace
import numpy

from rasm.datablocks.rna.structs import rna_definition
from rasm.materials.interchange.models import index_of_refraction, MODELS, turned, WHITE
from rasm.materials.interchange.trees import float_values, LiveTree, recorded, UNITS
from rasm.materials.interchange.values import converted, Frame, InexpressibleError, packed, PortValue, ReadNode
from rasm.materials.surfaces.closures import bsdf, closure_openpbr, openpbr_term, principled_openpbr, usual_value
from rasm.materials.surfaces.inputs import arithmetic, product, unit_factor, value_or
from rasm.materials.surfaces.normals import displacement, uv_frame
from rasm.nodes.expressions.simplification import simplified
from rasm.nodes.expressions.values import broadcast, Expr, Input, SCALAR_SOCKETS, socket_type_of, vector_math
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materialx.documents import length_units
from rasm.textures.materialx.networks import Feed, Network, Stated
from rasm.textures.materialx.surfaces import OPENPBR, OPENPBR_LENGTHS

# --- [VALUES] ---------------------------------------------------------------------------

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

_SCALED: Final = frozenset((*OPENPBR_LENGTHS, "emission_luminance"))
"""Inputs that count in the units of a scene."""

_NONE: Final = (0.0, 0.0, 0.0)

_RADIAL: Final = Expr.of(bpy.types.ShaderNodeTangent, socket_type=bpy.types.NodeSocketVector, members={"direction_type": "RADIAL", "axis": "Z", "uv_map": ""})
"""Direction around an object's own Z, along which Blender stretches a highlight that states none."""

_CLEAR: Final = Expr.of(bpy.types.ShaderNodeBsdfTransparent, inputs={"Color": WHITE}, socket_type=bpy.types.NodeSocketShader)

_MIRROR: Final = 0.25
"""Reflectance of the highest index OpenPBR takes, 3, above which a layer hides what is below it."""

# --- [TYPES] ----------------------------------------------------------------------------

type Light = tuple[Input, Input]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WRITING]


def shader_writer(document: Document, live: LiveTree, frame: Frame, value: Callable[[Input, str], Feed | None], kept: Callable[[Node, Expr], Node], /) -> Callable[[str, Expr], Node]:
    """Returns a function that writes the surface, volume or displacement of a material by `value`, each Blender node `kept` on what stands for it. A part no MaterialX node states raises `InexpressibleError`."""
    network, units = Network(document, live.labels), length_units()
    node = network.node
    surface = network.definition(OPENPBR, SURFACE_SHADER_TYPE_STRING)
    reach = frame.meters_per_unit / (1.0 if frame.scene_meters is None else frame.scene_meters)

    def told(expr: Expr, member: str, cause: str, reason: TextureReason = TextureReason.APPROXIMATED, /) -> None:
        frame.told(live.place(expr), member, cause, reason)

    def optional(expr: Expr, term: Input, member: str, /) -> Feed | None:
        """Writes a direction the surface also stands without."""
        try:
            return value(term, "vector3")
        except InexpressibleError as cause:
            told(expr, member, str(cause.args[-1]))
            return None

    # --- [SURFACE]

    def openpbr(expr: Expr, terms: Mapping[str, Input], /) -> Node:
        """Writes the inputs of OpenPBR that differ from its own defaults, those of a lobe that is off left out."""
        read = {name: term for name, term in terms.items() if _is_on(terms, name)}

        def stated(name: str, kind: str, /) -> Feed | None:
            match name, read.get(name):
                case "geometry_tangent" | "geometry_coat_tangent", tangent:
                    lobe, turns = ("coat", 0.0) if "coat" in name else ("specular", terms.get("tangent_turns", 0.0))
                    if read.get(f"{lobe}_roughness_anisotropy") in {None, 0.0}:
                        return None
                    return optional(expr, turned(value_or(tangent, _RADIAL), product(turns, tau), read.get(name.replace("tangent", "normal"))), "the direction its highlight stretches along")
                case _, None:
                    return None
                case "geometry_normal" | "geometry_coat_normal", normal:
                    return optional(expr, normal, "the relief of its coat" if "coat" in name else "its relief")
                case "emission_luminance", strength:
                    return value(product(strength, frame.white_luminance), kind)
                case "transmission_depth" | "subsurface_radius", length:
                    return value(product(length, frame.meters_per_unit / units[OPENPBR_LENGTHS[name]]), kind)
                case _, term:
                    return value(term, kind)

        def is_usual(port: PortElement, held: Feed, /) -> bool:
            return port.getValue() is not None and not isinstance(held, Node) and numpy.allclose(float_values(port.getValue()), float_values(held), atol=1e-6)

        given = {port.getName(): held for port in surface.getActiveInputs() if (held := stated(port.getName(), port.getType())) is not None and not is_usual(port, held)}
        return node(OPENPBR, SURFACE_SHADER_TYPE_STRING, live.label(expr), **{name: Stated(held, unit=OPENPBR_LENGTHS.get(name, "")) for name, held in given.items()})

    def closure(expr: Expr, leaf: Input, cover: Input, gain: float, lights: tuple[Light, ...], /) -> Node:
        """Writes one closure, covering a share of the surface and lit by the emission added to it."""
        terms, losses = _surface_terms(leaf, cover, lights, gain)
        for member, cause in losses:
            told(leaf if isinstance(leaf, Expr) else expr, member, cause)
        return openpbr(expr, terms)

    @cache
    def shader(expr: Expr, cover: Input = 1.0, gain: float = 1.0, lights: tuple[Light, ...] = (), /) -> Node:
        """Writes a shader and all it mixes, transparency beside one as its opacity and emission added to one as its own light."""
        leaf, covered, lit = _merged(expr, cover, lights)

        def side(term: Input, gain: float, /) -> Node:
            return shader(term.occurrence, covered, gain, lit) if _is_shader(term) else closure(expr, term, covered, gain, lit)

        match leaf:
            case Expr(kind=bpy.types.ShaderNodeMixShader, inputs=((_, factor), (_, below), (_, above))):
                made = node("mix", SURFACE_SHADER_TYPE_STRING, live.label(expr), bg=side(below, gain), fg=side(above, gain), mix=value(_share(factor), "float"))
            case Expr(kind=bpy.types.ShaderNodeAddShader, inputs=((_, first), (_, second))):
                made = node("mix", SURFACE_SHADER_TYPE_STRING, live.label(expr), bg=side(first, 2.0 * gain), fg=side(second, 2.0 * gain), mix=0.5)
            case _:
                made = closure(expr, leaf, covered, gain, lit)
        return kept(made, expr) if cover == gain == 1.0 and not lights else made

    # --- [VOLUME]

    def rate(term: Input, /) -> Feed | None:
        """Writes what a medium does along one Blender unit by the meter."""
        held = value(broadcast(_scaled(term, 1.0 / frame.meters_per_unit), bpy.types.NodeSocketColor), "color3")
        return converted(network, held, "vector3") if isinstance(held, Node) else held

    @cache
    def filling(expr: Expr, /) -> tuple[Node | None, Node | None]:
        """Writes what fills a volume and the light it gives off."""
        native = {str(name): term for name, term in expr.inputs}
        label = live.label(expr)
        match expr.kind, tuple(native.values()):
            case bpy.types.ShaderNodeMixShader | bpy.types.ShaderNodeAddShader, (*factor, first, second):
                category, ports, share = ("mix", ("bg", "fg"), {"mix": value(_share(factor[0]), "float")}) if factor else ("add", ("in1", "in2"), {})
                medium, glow = (
                    node(category, shape, label, **dict(zip(ports, sides, strict=True)), **share) if any(sides) else None
                    for shape, *sides in zip((VDF_TYPE_STRING, EDF_TYPE_STRING), filled(first), filled(second), strict=True)
                )
                return medium, glow
            case kind, _ if (rates := _volume_rates(kind, native)) is not None:
                absorption, scattering, light = rates
                if (phase := str(expr.members.get("phase", "HENYEY_GREENSTEIN"))) != "HENYEY_GREENSTEIN":
                    told(expr, "how it sends light on", f"MaterialX scatters by Henyey and Greenstein, not {phase.replace('_', ' ').title()}")
                if native.get("Blackbody Intensity", 0.0) != 0.0:
                    told(expr, "the glow of its temperature", "MaterialX lights a volume by a color", TextureReason.OMITTED)
                rated = {"absorption": rate(absorption), "scattering": rate(scattering), "anisotropy": value(native.get("Anisotropy", 0.0), "float")}
                medium = node("anisotropic_vdf", VDF_TYPE_STRING, live.label(expr), **rated) if absorption != scattering or absorption is not _NONE else None
                given = None if light is _NONE else rate(light)
                glow = None if given is None else converted(network, given, "color3")
                return medium, None if glow is None else node("uniform_edf", EDF_TYPE_STRING, live.label(expr), color=glow)
            case _:
                told(expr, "all it fills the volume with", f"MaterialX has no medium like {rna_definition(expr.kind).name}", TextureReason.OMITTED)
                return None, None

    def filled(term: Input, /) -> tuple[Node | None, Node | None]:
        return filling(term.occurrence) if isinstance(term, Expr) else (None, None)

    def volume(expr: Expr, /) -> Node:
        vdf, edf = filling(expr)
        if vdf is edf is None:
            raise InexpressibleError(live.place(expr), "MaterialX has no medium for any part of this volume")
        return kept(node("volume", VOLUME_SHADER_TYPE_STRING, live.label(expr), vdf=vdf, edf=edf), expr)

    # --- [DISPLACEMENT]

    def relief(expr: Expr, /) -> Node:
        """Writes how far a surface moves, by a height along its normal or by a vector in its tangent frame."""
        native, space = {str(name): held for name, held in expr.inputs}, str(expr.members.get("space", "OBJECT"))
        scale = product(native.get("Scale", 1.0), reach / ((frame.receiver.world_scale or 1.0) if space == "WORLD" else 1.0))
        match expr.kind:
            case bpy.types.ShaderNodeDisplacement:
                if native.get("Normal") is not None:
                    told(expr, "the direction it moves in", "MaterialX moves a surface by a height along its own normal")
                moved = value(arithmetic("SUBTRACT", native["Height"], native["Midlevel"]), "float")
            case bpy.types.ShaderNodeVectorDisplacement:
                moved = framed(expr, simplified(vector_math("SUBTRACT", native["Vector"], native["Midlevel"])), space.lower())
            case _:
                scale, moved = reach, framed(expr, expr, "object")
        far = None if moved is None else Stated(moved, unit="meter" if frame.scene_meters is None else "")
        return kept(node("displacement", DISPLACEMENT_SHADER_TYPE_STRING, live.label(expr), displacement=far, scale=value(scale, "float")), expr)

    def framed(expr: Expr, move: Input, space: str, /) -> Node:
        """Writes a move in the tangent frame MaterialX reads it in, along the surface, across it and out."""
        offset = value(move, "vector3")
        if space == "tangent":
            lanes = tuple(node("extract", "float", live.label(expr), **{"in": offset}, index=index) for index in (0, 2, 1))
        else:
            axes = (network.node(name, "vector3", name, space=space) for name in ("tangent", "bitangent", "normal"))
            lanes = tuple(node("dotproduct", "float", live.label(expr), in1=offset, in2=axis) for axis in axes)
        return node("combine3", "vector3", live.label(expr), **{f"in{index}": lane for index, lane in enumerate(lanes, 1)})

    outputs: Mapping[str, Callable[[Expr], Node]] = {"Surface": shader, "Volume": volume, "Displacement": relief}
    return lambda output, expr: outputs[output](expr if output == "Displacement" else expr.occurrence)


# --- [TERMS]


def _is_shader(term: Input, /) -> TypeGuard[Expr]:
    return isinstance(term, Expr) and term.socket_type is bpy.types.NodeSocketShader


def _share(factor: Input, /) -> Input:
    """Holds the factor of a mix within the unit interval, as Blender does."""
    return Expr.of(bpy.types.ShaderNodeClamp, factor, 0.0, 1.0, clamp_type="MINMAX") if isinstance(factor, Expr) else unit_factor(factor)


def _scaled(color: Input, gain: Input, /) -> Input:
    return color if gain == 1.0 else simplified(vector_math("SCALE", color, gain))


def _is_clear(term: Input, /) -> bool:
    return isinstance(term, Expr) and term.kind is bpy.types.ShaderNodeBsdfTransparent and dict(term.inputs).get("Color") == WHITE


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
        case Expr(kind=bpy.types.ShaderNodeMixShader, inputs=((_, factor), (_, below), (_, above))) if not lights and ((clear := _is_clear(below)) or _is_clear(above)):
            held, share = (above, _share(factor)) if clear else (below, arithmetic("SUBTRACT", 1.0, _share(factor)))
            return _merged(held, product(cover, share), lights)
        case Expr(kind=bpy.types.ShaderNodeAddShader, inputs=((_, first), (_, second))) if (light := _light(second)) is not None:
            return _merged(first, cover, (*lights, light))
        case Expr(kind=bpy.types.ShaderNodeAddShader, inputs=((_, first), (_, second))) if (light := _light(first)) is not None:
            return _merged(second, cover, (*lights, light))
        case _:
            return term, cover, lights


def _is_on(terms: Mapping[str, Input], name: str, /) -> bool:
    """Whether the lobe an input belongs to shades at all."""
    return all(terms.get(weight, 0.0) not in {None, 0.0} for start, weight in _LOBES.items() if name.startswith(start))


def _surface_terms(leaf: Input, cover: Input = 1.0, lights: tuple[Light, ...] = (), gain: float = 1.0, /) -> tuple[dict[str, Input], tuple[tuple[str, str], ...]]:
    """States a closure in the terms of OpenPBR, with the share it covers and the light added to it. `gain` makes up for the half another closure takes.

    Returns:
        Terms, and what of the closure they hold only nearly with its cause.
    """
    glow, terms, unlike = _light(leaf), dict[str, Input]({"base_weight": 0.0, "specular_weight": 0.0}), ()
    if glow is None and isinstance(leaf, Expr):
        native = {str(name): term for name, term in leaf.inputs}
        terms, unlike = closure_openpbr(leaf.kind, native, members=leaf.members)
        terms |= principled_openpbr(native) if leaf.kind is bpy.types.ShaderNodeBsdfPrincipled else {}
    own = (terms.get("emission_color"), terms.get("emission_luminance", 0.0)) if glow is None else glow
    lit = tuple((color, product(strength, gain)) for color, strength in (own, *lights) if strength not in {None, 0.0})
    veiled = lights and any(terms.get(name, 0.0) != 0.0 for name in ("coat_weight", "fuzz_weight"))
    glossy = gain != 1.0 and terms.get("specular_weight", 1.0) != 0.0 and terms.get("base_metalness", 0.0) != 1.0
    if lights and terms.get("geometry_opacity") == 0.0:
        passing = {"transmission_weight": 1.0, "transmission_color": WHITE, "geometry_thin_walled": 1.0, "geometry_opacity": 1.0}
        terms |= {**passing, "specular_weight": 0.0, "specular_ior": 1.0, "specular_roughness": 0.0}
    if lit:
        color, strength = lit[0] if len(lit) == 1 else (reduce(lambda held, more: simplified(vector_math("ADD", held, more)), starmap(_scaled, lit)), 1.0)
        terms |= {"emission_color": color, "emission_luminance": strength}
    if gain != 1.0:
        terms |= {"base_weight": product(terms.get("base_weight", 1.0), gain)}
    losses = (
        *(("its look", cause) for cause in unlike),
        *((("the light added to it", "OpenPBR sends all light through the coat and the fuzz"),) if veiled else ()),
        *((("how bright it is beside the shader added to it", "OpenPBR holds no more than a whole highlight"),) if glossy else ()),
    )
    return terms | {"geometry_opacity": product(terms.get("geometry_opacity", 1.0), cover)}, losses


def _volume_rates(kind: type[bpy.types.Node], native: Mapping[str, Input], /) -> tuple[Input, Input, Input] | None:
    """States what a volume shader absorbs, scatters and gives off along one Blender unit. Nothing for a shader without such rates."""
    color, density = native.get("Color"), native.get("Density", 1.0)

    def missing(held: Input, /) -> Input:
        return simplified(vector_math("SUBTRACT", 1.0, held))

    match kind:
        case bpy.types.ShaderNodeVolumeAbsorption:
            return _scaled(missing(color), density), _NONE, _NONE
        case bpy.types.ShaderNodeVolumeScatter:
            return _NONE, _scaled(color, density), _NONE
        case bpy.types.ShaderNodeVolumeCoefficients:
            absorption, scattering, light = (native.get(f"{name} Coefficients", _NONE) for name in ("Absorption", "Scatter", "Emission"))
            return absorption, scattering, _NONE if light == _NONE else light
        case bpy.types.ShaderNodeVolumePrincipled:
            passed = simplified(vector_math("POWER", native["Absorption Color"], 0.5))
            absorption = _scaled(simplified(vector_math("MULTIPLY", missing(color), missing(passed))), density)
            return absorption, _scaled(color, density), _NONE if native.get("Emission Strength", 0.0) == 0.0 else _scaled(native["Emission Color"], native["Emission Strength"])
        case bpy.types.ShaderNodeEmission:
            return _NONE, _NONE, _scaled(color, native["Strength"])
        case _:
            return None


# --- [READING]


def read_closure(node: ReadNode, /) -> Input:
    """Places the Blender shader of a MaterialX closure, a surface or a single lobe as Blender's OpenPBR node.

    Returns:
        The shader, `None` for a closure that shades nothing.

    Raises:
        MaterialXError: Blender has no shader like it.
    """
    terms, scene = node.terms, node.scene
    match node.category:
        case "dot":
            return terms["in"]
        case "mix" | "add" | "multiply" | "layer" if node.kind == DISPLACEMENT_SHADER_TYPE_STRING:
            raise MaterialXError(node.place, "Blender moves a surface by one displacement")
        case "mix" if node.kind != SURFACE_SHADER_TYPE_STRING:
            return _shares(terms["mix"], terms["bg"], terms["fg"])
        case "mix":
            mixed = _mixed(node.controls["mix"], terms["bg"], terms["fg"])
            returned = None if node.origin is None or mixed is None else _returned(node.origin, mixed, node.changed)
            return mixed if returned is None else returned
        case "add":
            return _sum(terms["in1"], terms["in2"])
        case "multiply":
            return _dimmed(terms["in1"], terms["in2"])
        case "layer":
            if node.kinds["base"] != VDF_TYPE_STRING:
                return _layered(node, terms["top"], terms["base"])
            node.told("the medium below its surface", "Blender fills a volume from its own output", TextureReason.OMITTED)
            return terms["top"]
        case "surface":
            return _shares(terms["opacity"], _CLEAR, _sum(terms["bsdf"], terms["edf"]))
        case "surface_unlit":
            passing, share = terms["transmission"], arithmetic("SUBTRACT", 1.0, terms["transmission"])
            emitted = None if share == 0.0 else _emission(terms["emission_color"], product(share, terms["emission"]))
            tint = broadcast(_scaled(terms["transmission_color"], passing), bpy.types.NodeSocketColor)
            return _shares(terms["opacity"], _CLEAR, _sum(emitted, None if passing == 0.0 else _placed(bpy.types.ShaderNodeBsdfTransparent, {"Color": tint})))
        case "convert":
            return _emission(node.controls["in"])
        case "uniform_edf":
            return _emission(node.controls["color"])
        case "conical_edf" | "measured_edf":
            node.told("the direction it sends light in", "Blender's emission leaves a surface evenly")
            return _emission(node.controls["color"])
        case "generalized_schlick_edf":
            if terms["color90"] != WHITE or terms["color0"] != WHITE:
                node.told("the light it gives off toward its edge", "Blender's emission leaves a surface evenly")
            return _dimmed(terms["base"], terms["color0"])
        case "absorption_vdf" | "anisotropic_vdf":
            rates = {f"{name} Coefficients": _scaled(terms.get(port, _NONE), scene.meters_per_unit) for name, port in (("Absorption", "absorption"), ("Scatter", "scattering"))}
            return _placed(bpy.types.ShaderNodeVolumeCoefficients, {**rates, "Anisotropy": terms.get("anisotropy", 0.0)}, phase="HENYEY_GREENSTEIN")
        case "volume":
            return _sum(terms["vdf"], _dimmed(terms["edf"], scene.meters_per_unit))
        case "displacement":
            return _displaced(node)
        case category if (model := MODELS.get(category)) is not None:
            found = model(node)
            returned = None if node.origin is None or category != OPENPBR else _amended(node.origin, _stated, found, node.changed)
            return _dimmed(_surface(found), terms.get("weight", 1.0)) if returned is None else returned
        case category:
            raise MaterialXError(node.place, "Blender has no shader like it", category)


def _stated(shader: Input, cover: Input = 1.0, lights: tuple[Light, ...] = (), gain: float = 1.0, /) -> dict[str, Input]:
    """States a shader as the one surface it is written as."""
    return _surface_terms(*_merged(shader, cover, lights), gain)[0]


def _returned(origin: Expr, read: Input, changed: frozenset[str], cover: Input = 1.0, lights: tuple[Light, ...] = (), gain: float = 1.0, /) -> Expr | None:
    """Carries what another program changed below a mix into the shaders it was written from, a side that stayed as it was untouched.

    Args:
        origin: Shader the mix was written from.
        read: What the document shows in its place.
        changed: Inputs of the mix that state something else, as `changes` names them.
        cover: Share of the surface it was written over.
        lights: Emission it was written with.
        gain: Factor its closures were written by, which makes up for the half that a sum gives each side.

    Returns:
        The shader, or nothing where it cannot hold a side.
    """
    leaf, covered, lit = _merged(origin, cover, lights)

    def side(name: str, was: Input, now: Input, grown: float, /) -> Input:
        if changed.isdisjoint((name, UNITS)) or not isinstance(was, Expr):
            return was
        if covered == grown == 1.0 and not lit:
            return now
        within = frozenset(held.removeprefix(f"{name}/") for held in changed if held == UNITS or held.startswith(f"{name}/"))
        match now:
            case Expr(kind=bpy.types.ShaderNodeMixShader):
                held = _returned(was, now, within, covered, lit, grown)
            case Expr(kind=bpy.types.ShaderNodeBsdfOpenPBR):
                held = _amended(was, lambda shader: _stated(shader, covered, lit, grown), _terms(now), within)
            case _:
                held = None
        return _dimmed(now, 1.0 / grown) if held is None and covered == 1.0 and not lit else held

    match leaf, read:
        case Expr(kind=bpy.types.ShaderNodeMixShader, inputs=((_, factor), (_, below), (_, above))), Expr(kind=bpy.types.ShaderNodeMixShader, inputs=((_, share), (_, low), (_, high))):
            sides = factor if "mix" not in changed else share, side("bg", below, low, gain), side("fg", above, high, gain)
        case Expr(kind=bpy.types.ShaderNodeAddShader, inputs=((_, first), (_, second))), Expr(kind=bpy.types.ShaderNodeMixShader, inputs=((_, 0.5), (_, low), (_, high))):
            sides = side("bg", first, low, 2.0 * gain), side("fg", second, high, 2.0 * gain)
        case _:
            return None

    def standing(shader: Expr, /) -> Expr:
        """Puts the sides in their place behind the transparency and light around them."""
        if shader is leaf:
            return replace(shader, inputs=tuple(zip((name for name, _ in shader.inputs), sides, strict=True)))
        return replace(shader, inputs=tuple((name, standing(term) if _is_shader(term) else term) for name, term in shader.inputs))

    return None if None in sides else standing(origin)


def _amended(origin: Expr, stated: Callable[[Expr], Mapping[str, Input]], found: Mapping[str, Input], changed: frozenset[str], /) -> Expr | None:
    """Carries what another program changed on a surface into the shader it was written from, each value to the one input that moves it and nothing else.

    Args:
        origin: Shader the surface was written from.
        stated: States a shader as the document does.
        found: What the document states now.
        changed: Terms that state something else, as `changes` names them.

    Returns:
        The shader, a Principled BSDF stated anew where no single input does and it still holds all of the surface, or nothing.
    """

    def shows(terms: Mapping[str, Input], name: str, /) -> bool:
        """Whether an input decides anything, as the weight of a lobe does and the rest of one that is off or behind a whole metal does not."""
        return (name in _LOBES.values() or _is_on(terms, name)) and not (terms.get("base_metalness") == 1.0 and name.startswith(("transmission_", "subsurface_")))

    def carried(shader: Expr | None, name: str, /) -> Expr | None:
        before = {} if shader is None else stated(shader)
        if shader is None or not shows(found, name) or _is_alike(_term(before, name), found[name]):
            return shader

        def fits(held: Expr, /) -> bool:
            after = stated(held)
            others = (other for other in after.keys() | before.keys() if other != name and shows(after, other))
            return _is_alike(_term(after, name), found[name]) and all(_is_alike(after.get(other), before.get(other)) for other in others)

        return next(filter(fits, _variants(shader, found[name], _term(before, name))), None)

    names = found.keys() & (changed | (_SCALED if UNITS in changed else frozenset()))
    returned = None if "" in changed else reduce(carried, sorted(names), origin)
    if returned is not None or origin.kind is not bpy.types.ShaderNodeBsdfPrincipled:
        return returned
    made = bsdf({name: term for name, term in found.items() if shows(found, name)})
    whole = replace(origin, inputs=tuple({**dict(origin.inputs), **dict(made.inputs)}.items()))
    after = stated(whole) if made.kind is origin.kind else {}
    return whole if all(_is_alike(_term(after, name), term) for name, term in found.items() if shows(found, name)) else None


def _variants(shader: Expr, wanted: Input, held: Input, /) -> Iterator[Expr]:
    """Lists the shader with a value in place of each input like it, or with a number grown as much as the one it stands for."""
    grown = wanted / held if isinstance(wanted, int | float) and isinstance(held, int | float) and held else 1.0
    for index, (name, term) in enumerate(shader.inputs):
        given: Iterable[Input] = ()
        if _is_shader(term):
            given = _variants(term, wanted, held)
        elif (socket_type_of(term) in SCALAR_SOCKETS) == (socket_type_of(wanted) in SCALAR_SOCKETS):
            given = (wanted, *((term * grown,) if isinstance(term, int | float) and grown != 1.0 else ()))
        yield from (replace(shader, inputs=(*shader.inputs[:index], (name, value), *shader.inputs[index + 1 :])) for value in given)


def _terms(shader: Expr, /) -> dict[str, Input]:
    return {openpbr_term(str(name)): term for name, term in shader.inputs}


def _term(terms: Mapping[str, Input], name: str, /) -> Input:
    """Reads a term of a surface, or what OpenPBR takes for a number or color left out."""
    value = terms.get(name)
    return usual_value(bpy.types.ShaderNodeBsdfOpenPBR, name) if value is None and not name.endswith(("normal", "tangent")) else value


def _is_alike(first: Input, second: Input, /) -> bool:
    """Whether two terms hold the same, numbers as far as a document keeps them."""
    match first, second:
        case Expr(), Expr():
            return recorded(first, lambda _: None) == recorded(second, lambda _: None)
        case (Expr() | None, _) | (_, Expr() | None):
            return first is second
        case _:
            return numpy.allclose(float_values(first)[:3], float_values(second)[:3], rtol=1e-4, atol=1e-5)


def _surface(terms: Mapping[str, Input], /) -> Expr:
    """Places Blender's OpenPBR node, a stretched highlight along the tangent where nothing states another direction."""
    lobes = {"specular": "geometry_tangent", "coat": "geometry_coat_tangent"}
    along = {tangent: uv_frame("")[1] for lobe, tangent in lobes.items() if terms.get(f"{lobe}_roughness_anisotropy") not in {None, 0.0} and terms.get(tangent) is None}
    return bsdf({**terms, **along}, kind=bpy.types.ShaderNodeBsdfOpenPBR)


def _displaced(node: ReadNode, /) -> Expr:
    """Reads a move along the normal by a height, or in the tangent frame by a vector."""
    height, unit = node.inputs["displacement"], node.scene.meters_per_unit
    scale = product(node.terms["scale"], node.scene.distance(PortValue(1.0, unit=height.unit), unit))
    if node.width("displacement") == 1:
        return displacement(height.term, scale=scale)
    along, across, out = map(height.channel, range(3))
    return Expr.of(bpy.types.ShaderNodeVectorDisplacement, packed((along, out, across)).term, 0.0, scale, socket_type=bpy.types.NodeSocketVector, space="TANGENT")


def _placed(kind: type[bpy.types.Node], inputs: Mapping[str, Input], /, **members: str) -> Expr:
    """Places a shader over its inputs by name."""
    return Expr.of(kind, inputs=inputs, socket_type=bpy.types.NodeSocketShader, members=members)


def _emission(color: Input, strength: Input = 1.0, /) -> Expr:
    return _placed(bpy.types.ShaderNodeEmission, {"Color": broadcast(color, bpy.types.NodeSocketColor), "Strength": strength})


def _shares(factor: Input, below: Input, above: Input, /) -> Input:
    """Mixes two shaders, or takes the one a number leaves alone."""
    if isinstance(factor, int | float) and not 0.0 < factor < 1.0:
        return above if factor >= 1.0 else below
    return _mixed(factor, below, above)


def _mixed(factor: Input, below: Input, above: Input, /) -> Expr | None:
    """Mixes two shaders by a node a person can turn either way, which clamps the factor on its own."""
    match factor:
        case Expr(kind=bpy.types.ShaderNodeClamp, inputs=((_, held), (_, 0.0), (_, 1.0))):
            return _mixed(held, below, above)
        case _:
            return None if below is above is None else Expr.of(bpy.types.ShaderNodeMixShader, factor, below, above, socket_type=bpy.types.NodeSocketShader)


def _sum(first: Input, second: Input, /) -> Input:
    return Expr.of(bpy.types.ShaderNodeAddShader, first, second, socket_type=bpy.types.NodeSocketShader) if first is not None and second is not None else value_or(first, second)


def _changed(shader: Input, change: Callable[[dict[str, Input]], Mapping[str, Input]], /) -> Input:
    """Restates every OpenPBR surface a shader mixes, and leaves its other shaders."""
    match shader:
        case Expr(kind=bpy.types.ShaderNodeBsdfOpenPBR):
            return _surface(change(_terms(shader)))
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
            colored = socket_type_of(gain) not in SCALAR_SOCKETS
            return _emission(simplified(vector_math("MULTIPLY", color, gain)), strength) if colored else _emission(color, product(strength, gain))
        case _:
            return _shares(gain, None, shader) if socket_type_of(gain) in SCALAR_SOCKETS else _changed(shader, partial(_tinted, gain))


def _tinted(tint: Input, terms: dict[str, Input], /) -> dict[str, Input]:
    """Multiplies every color a surface returns light in."""
    names = ("base_color", "transmission_color", "subsurface_color", "fuzz_color", *(("specular_color",) if terms.get("base_metalness", 0.0) != 1.0 else ()))
    return terms | {
        name: broadcast(simplified(vector_math("MULTIPLY", terms[name] if name in terms else usual_value(bpy.types.ShaderNodeBsdfOpenPBR, name), tint)), bpy.types.NodeSocketColor) for name in names
    }


def _layered(node: ReadNode, top: Input, base: Input, /) -> Input:
    """Lays a fiber or a clear highlight over a surface as its fuzz, its own highlight or its coat."""
    weight, lobe = (top.inputs[0][1], top.inputs[-1][1]) if isinstance(top, Expr) and top.kind is bpy.types.ShaderNodeMixShader and len(top.inputs) == 2 else (1.0, top)
    held = _terms(lobe) if isinstance(lobe, Expr) and lobe.kind is bpy.types.ShaderNodeBsdfOpenPBR else {}
    if top is None or base is None:
        return value_or(top, base)
    if held.get("base_metalness") == 1.0 and not isinstance(facing := held["base_color"], Expr):
        if (green := float_values(facing)[1]) > _MIRROR:
            return top
        node.told("how much its upper layer reflects toward the edge", "OpenPBR takes an index of refraction")
        held |= {"base_weight": 0.0, "specular_color": WHITE, "specular_ior": index_of_refraction(green)}
    if held.get("base_weight") != 0.0:
        node.told("the light its upper layer keeps from the lower one", "Blender adds shaders at full strength")
        return _sum(top, base)

    def laid(terms: dict[str, Input], /) -> Mapping[str, Input]:
        if held.get("fuzz_weight", 0.0) != 0.0:
            return terms | {name: term for name, term in held.items() if name.startswith("fuzz_")} | {"fuzz_weight": weight}
        shine = {name: term for name, term in held.items() if name.startswith(("specular_", "thin_film_", "geometry_"))} | {"specular_weight": weight}
        if terms.get("specular_weight") == 0.0 and terms.get("transmission_weight", 0.0) == 0.0:
            return terms | shine
        geometry = {"geometry_normal": "geometry_coat_normal", "geometry_tangent": "geometry_coat_tangent"}
        coat = {geometry.get(name, name.replace("specular_", "coat_")): term for name, term in shine.items() if not name.startswith("thin_film_")}
        return terms | coat | {"coat_darkening": 0.0}

    return _changed(base, laid)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
