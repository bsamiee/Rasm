"""Translate MaterialX node definitions to Blender closures, textures and displacement."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Final, Literal, Self

import bpy
from expression import NOTHING
from MaterialX import PyMaterialXCore
from MaterialX.PyMaterialXCore import (
    BSDF_TYPE_STRING,
    Color3,
    Color4,
    DISPLACEMENT_SHADER_TYPE_STRING,
    Document,
    EDF_TYPE_STRING,
    LinearUnitConverter,
    NodeDef,
    NodeGraph,
    Output,
    PortElement,
    SURFACE_SHADER_TYPE_STRING,
    VDF_TYPE_STRING,
    Vector2,
    Vector3,
    Vector4,
    VOLUME_SHADER_TYPE_STRING,
)
from MaterialX.PyMaterialXFormat import FileSearchPath
from msgspec import Struct
from msgspec.structs import replace
import numpy
import PyOpenColorIO

from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.units import length_scale
from rasm.image_data.color.management import working_space
from rasm.image_data.settings import ImageSettings
from rasm.materials.interchange.imports.operations import added_shaders, FRAME_AXES, HeightField, mixed_values, native_operation, normal_map, Opinion, packed_value, PortValue, shading_frame
from rasm.materials.surfaces.closures import bsdf, conductor_bsdf
from rasm.materials.surfaces.inputs import product, unit_factor
from rasm.materials.surfaces.normals import displacement, uv_frame
from rasm.materials.texture_maps.sampling import ADDRESS_MODES, IMAGE_INTERPOLATION, image_texture
from rasm.nodes.expressions.values import broadcast, Expr, Input, math, mix, vector_math
from rasm.nodes.settings.images import FileImage
from rasm.rasters.color.identifiers import named_space
from rasm.rasters.color.processors import space_processor, WorkingSpace
from rasm.records.faults import converted_value
from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.documents import data_library, resolved_filename, search_path
from rasm.textures.materialx.graph import component_count, graph_values, selected_output, unwrap

# --- [VALUES] ---------------------------------------------------------------------------

SURFACE_LENGTHS: Final[Mapping[str, str]] = MappingProxyType({"transmission_depth": "centimeter", "subsurface_radius": "centimeter", "thin_film_thickness": "micron"})
CLOSURE_TYPES: Final = frozenset((BSDF_TYPE_STRING, EDF_TYPE_STRING, VDF_TYPE_STRING, SURFACE_SHADER_TYPE_STRING, VOLUME_SHADER_TYPE_STRING, DISPLACEMENT_SHADER_TYPE_STRING))

# --- [TYPES] ----------------------------------------------------------------------------


class Instance(Struct, frozen=True, kw_only=True):
    """Scene description around one placed MaterialX node.

    Attributes:
        meters_per_unit: Length of one scene unit in meters.
        blender_authored: Whether Blender's exporter wrote the node.
        source_space: Color space its `sourceColorSpace` input states.
        metadata: Blender settings the exporter recorded on the node.
        units: Distance unit stated on each input.
        charts: Reads the UV charts of the scene's meshes.
    """

    meters_per_unit: float
    blender_authored: bool = False
    source_space: str = ""
    metadata: Mapping[str, object] = MappingProxyType({})
    units: Mapping[str, str] = MappingProxyType({})
    charts: Callable[[], frozenset[str]] = frozenset


class PlacedNode(Struct, frozen=True, kw_only=True):
    """One MaterialX node output with its evaluated inputs.

    Attributes:
        kind: MaterialX type of the output.
        inputs: Input values by name, in declaration order.
        kinds: MaterialX type of each input.
        instance: Scene description around the node.
    """

    kind: str
    inputs: Mapping[str, PortValue]
    kinds: Mapping[str, str]
    instance: Instance

    @property
    def terms(self) -> dict[str, Input]:
        """Input expressions and literals by name."""
        return {key: value.term for key, value in self.inputs.items()}


class Definitions(Struct, frozen=True, kw_only=True):
    """MaterialX definitions translated under one scene scale and OpenColorIO configuration.

    Attributes:
        config: OpenColorIO configuration resolving authored color spaces.
        working: Linear space of Blender's shader values.
        library: MaterialX standard data library.
        search: Folders searched for a relative file name.
        units: Length of each MaterialX distance unit in meters.
        scene_scale: Length of one Blender unit in meters.
        sockets: OpenPBR socket identifiers by MaterialX input name.
        load: Declares the image at a path under its settings.
    """

    config: PyOpenColorIO.Config
    working: WorkingSpace
    library: Document
    search: FileSearchPath
    units: Mapping[str, float]
    scene_scale: float
    sockets: Mapping[str, str]
    load: Callable[[str, ImageSettings], FileImage]

    @classmethod
    def of(cls, scene: bpy.types.Scene | None, load: Callable[[str, ImageSettings], FileImage], /) -> Self:
        """Reads the scene's length unit with the open file's working space and OpenColorIO configuration."""
        library = data_library()
        distance = next(kind for kind in library.getUnitTypeDefs() if kind.getName() == "distance")
        units = LinearUnitConverter.create(distance).getUnitScale()
        shader = bpy.types.ShaderNodeBsdfOpenPBR
        with bpy.data.temp_data() as data:
            node = data.node_groups.new(shader.__name__, rna_definition(bpy.types.ShaderNodeTree).identifier).nodes.new(rna_definition(shader).identifier)
            sockets = {socket.identifier.lower().replace(" ", "_"): socket.identifier for socket in node.inputs}
        return cls(
            config=PyOpenColorIO.GetCurrentConfig(),
            working=working_space(),
            library=library,
            search=search_path(),
            units=units,
            scene_scale=length_scale(scene.unit_settings) if scene is not None else units["meter"],
            sockets=sockets,
            load=load,
        )

    def literal(self, value: object, kind: str, /, *, opinion: Opinion | None = None, encoding: str = "", unit: str = "") -> PortValue:
        """Convert a MaterialX literal to Blender units and working color space."""
        match value:
            case "" if kind in CLOSURE_TYPES:
                return PortValue(None, opinion=opinion)
            case None | bool() | int() | float() | str():
                return PortValue(value, opinion=opinion, unit=unit)
            case tuple() | Vector2() | Vector3() | Vector4() | Color3() | Color4():
                channels = tuple(map(float, numpy.asarray(value, dtype=numpy.float64)))
                space = ((opinion.inherited_space if opinion is not None else "") or encoding) if kind.startswith("color") else ""
                managed = bool(space) and space != PyOpenColorIO.ROLE_DATA
                converted = (*unwrap(space, space_processor(self.config, space, self.working)).applyRGB(list(channels[:3])), *channels[3:]) if managed else channels
                padded = (*converted, 0.0) if len(converted) == 2 else converted
                return PortValue((*padded, 1.0) if kind == "color3" else padded, opinion=opinion, unit=unit)
            case _:
                raise MaterialXError("unsupported MaterialX literal", value)

    def port_value(self, port: PortElement, /) -> PortValue:
        """Reads a value authored in a MaterialX document, or the geometry an unconnected input falls back to."""
        value, kind, encoding = port.getValue(), port.getType(), port.getActiveColorSpace()
        match value:
            case None if isinstance(port, PyMaterialXCore.Input) and port.getDefaultGeomPropString() == "UV0":
                return PortValue(uv_frame("")[0], coordinates=frozenset(("",)))
            case str() if kind == "filename":
                return PortValue(resolved_filename(port, self.search), encoding=encoding)
            case _:
                return self.literal(value, kind, encoding=encoding, unit=port.getUnit() or port.getActiveUnit())

    def reader(self, scope: Document | NodeGraph, instance: Instance, /, *, interface: Callable[[str], PortValue] | None = None) -> Callable[[PortElement], PortValue]:
        """Read the graph with units applied independently at each connection and interface."""
        return graph_values(
            scope,
            lambda _, declaration, output, operand: self.translate(declaration, output, operand, instance=instance),
            self.port_value,
            interface=interface,
            connection=lambda port, value: value.at_unit(port.getUnit()),
        )

    def length(self, node: PlacedNode, key: str, target: float, default: str = "", /) -> Input:
        """Convert an authored distance to the target coordinate system."""
        held, instance = node.inputs[key], node.instance
        unit = held.unit or (held.opinion.unit if held.opinion is not None else "")
        inherited = instance.blender_authored and default == "centimeter" and not unit
        scale = instance.meters_per_unit if inherited else self.units[unit or default] if unit or default else target
        match node.kinds[key], scale / target:
            case _, 1.0:
                return held.term
            case "vector3", factor:
                return vector_math("SCALE", held.term, factor)
            case _, factor:
                return product(held.term, factor)

    def translate(self, declaration: NodeDef, output: Output, operand: Callable[[PyMaterialXCore.Input], PortValue], /, *, instance: Instance | None = None) -> PortValue:
        """Build a native shader node or expand its MaterialX implementation graph."""
        name, kind = declaration.getNodeString(), output.getType()
        if name == "normalize" and instance is not None and isinstance(chart := instance.metadata.get("tangentChart"), str):
            return PortValue(uv_frame(chart)[1], coordinates=frozenset((None,)))
        ports = {port.getName(): port for port in declaration.getActiveInputs()}
        implementation = declaration.getImplementation()
        placed = instance if instance is not None else Instance(meters_per_unit=self.scene_scale)

        def resolved(port: PyMaterialXCore.Input, /) -> PortValue:
            return operand(port).at_unit(placed.units.get(port.getName(), ""))

        def expanded(graph: NodeGraph, /) -> PortValue:
            frame = Instance(meters_per_unit=placed.meters_per_unit, charts=placed.charts)
            resolve = self.reader(graph, frame, interface=lambda key: resolved(ports[key]))
            return resolve(selected_output(graph, output.getName()))

        if declaration.getDocument() != self.library and isinstance(implementation, NodeGraph):
            return expanded(implementation)
        node = PlacedNode(kind=kind, inputs={key: resolved(port) for key, port in ports.items()}, kinds={key: port.getType() for key, port in ports.items()}, instance=placed)
        if name in TRANSLATIONS and (translated := TRANSLATIONS[name](self, node)) is not None:
            return translated
        try:
            return native_operation(name, output.getName(), kind, node.inputs, {key: component_count(shape) for key, shape in node.kinds.items()})
        except MaterialXError:
            if not isinstance(implementation, NodeGraph):
                raise
        return expanded(implementation)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TEXTURES]


def sampled_image(definitions: Definitions, node: PlacedNode, /) -> PortValue:
    """Samples a static image file through its own UV coordinates and color space."""
    kind, inputs = node.kind, node.inputs
    filename, coordinates, border = (inputs[key] for key in ("file", "texcoord", "default"))
    path = filename.term or ""
    address_u, address_v, sample = (inputs[key].term for key in ("uaddressmode", "vaddressmode", "filtertype"))
    if not isinstance(path, str) or not isinstance(address_u, str) or address_u != address_v or not isinstance(sample, str):
        raise MaterialXError("MaterialX image requires static file and matching U/V address modes")
    if any(inputs[key].term not in {"", None} for key in ("layer", "framerange")) or inputs["frameoffset"].term != 0 or inputs["frameendaction"].term != "constant":
        raise MaterialXError("MaterialX image layer or frame sequence")
    if not path:
        return border
    color, opinion = kind.startswith("color"), filename.opinion or Opinion()
    space = node.instance.source_space or opinion.space or (filename.encoding or opinion.inherited_space if color else PyOpenColorIO.ROLE_DATA)
    known = named_space(definitions.config, space).map(PyOpenColorIO.ColorSpace.getName) if space else NOTHING
    if space and known.is_none():
        raise MaterialXError("unknown MaterialX color space", space)
    texture = image_texture(
        definitions.load(path, ImageSettings(colorspace=known.to_optional(), alpha_mode="CHANNEL_PACKED")),
        uv_frame("")[0] if coordinates.term is None else coordinates.term,
        members={"extension": ADDRESS_MODES[address_u][0], "interpolation": IMAGE_INTERPOLATION[sample]},
    )
    sampled = PortValue(texture, (*(PortValue(texture).channel(index) for index in range(3)), texture.at("Alpha")))
    size = component_count(kind)
    if address_u == "constant" and any(border.channel(index) != 0.0 for index in range(size)):
        raise MaterialXError("nonzero MaterialX image border cannot be represented by Blender Clip", path)
    projected = sampled if color else packed_value(tuple(sampled.channel(index) for index in range(size)), color=False)
    charts = frozenset(("",)) if coordinates.term is None else coordinates.coordinates or frozenset((None,))
    return replace(projected, coordinates=frozenset((None,)), samples=charts)


def texture_coordinates(_: Definitions, node: PlacedNode, /) -> PortValue | None:
    """Reads a UV chart the stage's meshes hold, leaving any other property to a geometry attribute."""
    match node.terms:
        case {"geomprop": str(chart), "default": (0.0, 0.0, 0.0)} if node.kind == "vector2" and chart in node.instance.charts():
            return PortValue(uv_frame(chart)[0], coordinates=frozenset((chart,)))
        case _:
            return None


# --- [GEOMETRY]


def normal_vector(_: Definitions, node: PlacedNode, /) -> PortValue:
    """Restores a recorded normal basis or takes the chart of a normal texture without an explicit frame."""
    inputs, metadata = node.inputs, node.instance.metadata
    recorded = metadata.get("normalChart")
    inferred = (node.instance.blender_authored or None not in inputs["in"].samples) and any(inputs[axis].term is None for axis in FRAME_AXES[:2])
    charts = (recorded,) if isinstance(recorded, str) else tuple(inputs["in"].samples) if inferred else ()
    match charts or ("",):
        case (str(chart),):
            base = converted_value(Literal["ORIGINAL", "DISPLACED"], node, metadata.get("normalBase")).to_option().to_optional()
            return normal_map(inputs, component_count(node.kinds["scale"]), chart, base=base, invert=metadata.get("bumpInvert"), filter_width=metadata.get("bumpFilterWidth"))
        case _:
            raise MaterialXError("normal texture requires one identifiable UV chart", charts)


def height_field(_: Definitions, node: PlacedNode, /) -> PortValue | None:
    """Keeps a height sampled over the active chart for its normal map."""
    terms = node.terms
    return PortValue(HeightField(terms["in"], terms["scale"])) if node.inputs["texcoord"].coordinates == frozenset(("",)) else None


def displaced(definitions: Definitions, node: PlacedNode, /) -> PortValue:
    """Displaces along the normal by a height, or in tangent space by a vector."""
    target = node.instance.meters_per_unit
    height, scale = (definitions.length(node, key, target) for key in ("displacement", "scale"))
    if component_count(node.kinds["displacement"]) == 1:
        return PortValue(displacement(height, scale=scale))
    tangent, bitangent, normal = map(PortValue(height).channel, range(3))
    direction = packed_value((tangent, normal, bitangent), color=True)
    return PortValue(Expr.of(bpy.types.ShaderNodeVectorDisplacement, direction.term, 0.0, scale, socket_type=bpy.types.NodeSocketVector, members={"space": "TANGENT"}))


# --- [CLOSURES]


def open_pbr(definitions: Definitions, node: PlacedNode, /) -> PortValue:
    """Places Blender's OpenPBR node with its lengths in scene units and its film in micrometers."""
    scale, micron = definitions.scene_scale, definitions.units["micron"]
    supplied = {
        definitions.sockets[key]: definitions.length(node, key, micron if unit == "micron" else scale, unit) if (unit := SURFACE_LENGTHS.get(key)) is not None else term
        for key, term in node.terms.items()
        if term is not None
    }
    return PortValue(bsdf(supplied, kind=bpy.types.ShaderNodeBsdfOpenPBR))


def conductor(definitions: Definitions, node: PlacedNode, /) -> PortValue | None:
    """Places Blender's physical conductor, turning the two GGX widths into roughness, anisotropy and a tangent."""
    terms = node.terms
    if terms["distribution"] != "ggx" or terms["retroreflective"] is not False:
        return None
    x, y = (node.inputs["roughness"].channel(index) for index in range(2))
    normal, tangent = terms["normal"], terms["tangent"]
    basis = tangent if tangent is not None else shading_frame("tangent")
    turned = vector_math("CROSS_PRODUCT", normal if normal is not None else shading_frame("normal"), basis)
    match x, y:
        case float(), float():
            narrow, wide, oriented = min(x, y), max(x, y), turned if y > x else basis
        case _:
            narrow, wide = math("MINIMUM", x, y), math("MAXIMUM", x, y)
            oriented = mix(math("GREATER_THAN", y, x), basis, turned, socket_type=bpy.types.NodeSocketVector)
    ratio = 1.0 if wide == 0.0 else narrow / wide if isinstance(wide, float) else math("DIVIDE", narrow, wide)
    lobe = conductor_bsdf(
        broadcast(terms["ior"], bpy.types.NodeSocketVector),
        broadcast(terms["extinction"], bpy.types.NodeSocketVector),
        roughness=(wide * narrow) ** 0.25,
        anisotropy=unit_factor((1.0 - ratio) / 0.9),
        normal=normal,
        tangent=oriented,
        film_nm=(definitions.length(node, "thinfilm_thickness", definitions.units["nanometer"], "nanometer"), terms["thinfilm_ior"], None),
    )
    distribution = node.instance.metadata.get("conductorDistribution")
    held = replace(lobe, members={**lobe.members, "distribution": distribution}) if distribution in {"GGX", "MULTI_GGX", "BECKMANN"} else lobe
    weight = terms["weight"]
    return PortValue(held if weight == 1.0 else mixed_values(weight, None, held))


def shaded_surface(_: Definitions, node: PlacedNode, /) -> PortValue:
    """Adds emission to a BSDF and mixes transparency by the surface opacity."""
    terms = node.terms
    emission = Expr.of(bpy.types.ShaderNodeEmission, terms["edf"], 1.0, socket_type=bpy.types.NodeSocketShader) if terms["edf"] is not None else None
    shading, opacity = added_shaders(terms["bsdf"], emission), terms["opacity"]
    transparent = Expr.of(bpy.types.ShaderNodeBsdfTransparent, socket_type=bpy.types.NodeSocketShader)
    return PortValue(shading if opacity == 1.0 else mixed_values(opacity, transparent, shading))


def unlit_surface(_: Definitions, node: PlacedNode, /) -> PortValue:
    """Translate MaterialX unlit emission, straight-through transmission and cutout coverage."""
    terms = node.terms
    transmission, opacity = (unit_factor(terms[name]) for name in ("transmission", "opacity"))
    tint = terms["transmission_color"]
    match tint, transmission:
        case (float(red), float(green), float(blue), _), float(gain):
            attenuated = (red * gain, green * gain, blue * gain, 1.0)
        case _:
            attenuated = vector_math("SCALE", tint, transmission)
    emitted = Expr.of(bpy.types.ShaderNodeEmission, terms["emission_color"], product(1.0 - transmission, terms["emission"]), socket_type=bpy.types.NodeSocketShader)
    transmitted = Expr.of(bpy.types.ShaderNodeBsdfTransparent, attenuated, socket_type=bpy.types.NodeSocketShader)
    uncovered = Expr.of(bpy.types.ShaderNodeBsdfTransparent, socket_type=bpy.types.NodeSocketShader)
    surface = emitted if transmission == 0.0 else added_shaders(emitted, transmitted)
    return PortValue(mixed_values(opacity, uncovered, surface))


def volume_coefficients(*coefficients: tuple[str, Input]) -> Expr:
    """Places Blender's volume node over absorption, scattering and emission coefficients."""
    return Expr(kind=bpy.types.ShaderNodeVolumeCoefficients, socket="Volume", socket_type=bpy.types.NodeSocketShader, inputs=coefficients)


def scattering_medium(_: Definitions, node: PlacedNode, /) -> PortValue:
    """Places an absorbing medium that scatters where its definition states a coefficient."""
    terms = node.terms
    return PortValue(
        volume_coefficients(("Absorption Coefficients", terms["absorption"]), ("Scatter Coefficients", terms.get("scattering", (0.0, 0.0, 0.0))), ("Anisotropy", terms.get("anisotropy", 0.0)))
    )


def shaded_volume(_: Definitions, node: PlacedNode, /) -> PortValue:
    """Adds an emission density to a volume distribution."""
    medium, emission, black = node.terms["vdf"], node.terms["edf"], (0.0, 0.0, 0.0)
    if emission is None:
        return PortValue(medium)
    return PortValue(added_shaders(medium, volume_coefficients(("Absorption Coefficients", black), ("Scatter Coefficients", black), ("Emission Coefficients", emission))))


def mixed_closures(_: Definitions, node: PlacedNode, /) -> PortValue | None:
    """Mixes two closures, leaving a numeric mix to arithmetic."""
    terms = node.terms
    return PortValue(mixed_values(terms["mix"], terms["bg"], terms["fg"])) if node.kind in {BSDF_TYPE_STRING, VDF_TYPE_STRING, SURFACE_SHADER_TYPE_STRING, VOLUME_SHADER_TYPE_STRING} else None


def added_closures(_: Definitions, node: PlacedNode, /) -> PortValue | None:
    """Adds closures, leaving a numeric sum to arithmetic."""
    return PortValue(added_shaders(*node.terms.values())) if node.kind in {BSDF_TYPE_STRING, VDF_TYPE_STRING} else None


# --- [COMPOSITION] ----------------------------------------------------------------------

TRANSLATIONS: Final[Mapping[str, Callable[[Definitions, PlacedNode], PortValue | None]]] = MappingProxyType({
    "absorption_vdf": scattering_medium,
    "add": added_closures,
    "anisotropic_vdf": scattering_medium,
    "conductor_bsdf": conductor,
    "displacement": displaced,
    "geompropvalue": texture_coordinates,
    "heighttonormal": height_field,
    "image": sampled_image,
    "mix": mixed_closures,
    "normalmap": normal_vector,
    "open_pbr_surface": open_pbr,
    "surface": shaded_surface,
    "surface_unlit": unlit_surface,
    "uniform_edf": lambda _, node: node.inputs["color"],
    "volume": shaded_volume,
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
