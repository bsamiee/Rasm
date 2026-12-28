"""Write Blender shader values as MaterialX nodes, and read them back as Blender expressions."""

from collections.abc import Callable, Mapping
from functools import cache, partial, reduce
from itertools import chain
from math import cos, pi, radians, sin
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import NOTHING, option
from MaterialX import PyMaterialXCore
from MaterialX.PyMaterialXCore import (
    BSDF_TYPE_STRING,
    DISPLACEMENT_SHADER_TYPE_STRING,
    Document,
    EDF_TYPE_STRING,
    Node,
    NodeDef,
    NodeGraph,
    Output,
    PortElement,
    SURFACE_SHADER_TYPE_STRING,
    VDF_TYPE_STRING,
    VOLUME_SHADER_TYPE_STRING,
)
import msgspec
from msgspec import Struct
import numpy
import PyOpenColorIO

from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.values import Value
from rasm.image_data.color.management import working_space
from rasm.image_data.images import image_colorspace
from rasm.image_data.settings import ImageSettings
from rasm.materials.interchange.nodes import COMPOSITES, CONTENTS, fractal, Operation, OPERATIONS, Port
from rasm.materials.interchange.trees import LiveTree, OUTPUT_VALUE
from rasm.materials.surfaces.fields import REFERENCE_WHITE
from rasm.materials.surfaces.inputs import arithmetic, product
from rasm.materials.surfaces.normals import bump, shading_vector, tangent_normal, uv_frame
from rasm.materials.texture_maps.sampling import ADDRESS_MODES, IMAGE_INTERPOLATION, image_texture, MATERIALX_ADDRESS
from rasm.materials.weathering.attributes import geometry_attribute
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, Input, math, mix, vector_math, vector_rotate
from rasm.nodes.settings.images import FileImage
from rasm.rasters.color.identifiers import named_space
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.records.faults import Fault, Faults
from rasm.records.hashes import content_hash
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materialx.documents import length_units, resolved_filename, search_path
from rasm.textures.materialx.graph import component_count, component_index, graph_values, selected_output, unwrap
from rasm.textures.materialx.networks import Network, Operand

# --- [VALUES] ---------------------------------------------------------------------------

SOCKET_KINDS: Final[Mapping[type[bpy.types.NodeSocket], str]] = MappingProxyType({
    bpy.types.NodeSocketFloat: "float",
    bpy.types.NodeSocketInt: "float",
    bpy.types.NodeSocketBool: "float",
    bpy.types.NodeSocketVector: "vector3",
    bpy.types.NodeSocketColor: "color3",
})
SLOPE_GAIN: Final = 16.0
"""Height per texture repeat that `heighttonormal` divides out."""
CLOSURES: Final = frozenset((BSDF_TYPE_STRING, EDF_TYPE_STRING, VDF_TYPE_STRING, SURFACE_SHADER_TYPE_STRING, VOLUME_SHADER_TYPE_STRING, DISPLACEMENT_SHADER_TYPE_STRING))
"""MaterialX types that hold shading in place of a value."""
_CHANNELS: Final = ("Red", "Green", "Blue")
_SPACES: Final[Mapping[str, str]] = MappingProxyType({
    "srgb_rec709_scene": "srgb_texture",
    REC709_SCENE: "lin_rec709",
    "lin_ap1_scene": "acescg",
    "g22_rec709_scene": "g22_rec709",
    "g18_rec709_scene": "g18_rec709",
    "srgb_p3d65_scene": "srgb_displayp3",
    "lin_p3d65_scene": "lin_displayp3",
})
_GENERATED: Final = Expr.of(bpy.types.ShaderNodeTexCoord, socket="Generated", socket_type=bpy.types.NodeSocketVector)

# --- [TYPES] ----------------------------------------------------------------------------


class Frame(Struct, frozen=True, kw_only=True):
    """Scene and object a written material is read on.

    Attributes:
        meters_per_unit: Length of one Blender unit.
        scene_meters: Meters in one unit of the receiving scene, `None` for a document that states its own units.
        world_scale: Size of the object in the world against its own coordinates.
        white_luminance: Light in cd/m² that Blender renders as 1.
        charts: Mesh property that holds each UV map, by the map's name.
        primary: Property of the UV map drawn by default, empty for the first one a renderer finds.
        densities: Repeats of each UV property along one Blender unit of the surface, by property name.
        bounds: Corner and size of the box that generated coordinates span.
        image: Places an image beside the material and answers its reference.
        tangents: Names the mesh properties holding a chart's tangent and bitangent.
        baked: Samples a live output over the object and answers the image, absent where nothing can be baked.
    """

    meters_per_unit: float
    scene_meters: float | None = None
    world_scale: float = 1.0
    white_luminance: float = REFERENCE_WHITE
    charts: Mapping[str, str] = MappingProxyType({})
    primary: str = ""
    densities: Mapping[str, float] = MappingProxyType({})
    bounds: tuple[tuple[float, float, float], tuple[float, float, float]] | None = None
    image: Callable[[bpy.types.Image], str | None] = lambda _: None
    tangents: Callable[[str], tuple[str, str] | None] = lambda _: None
    baked: Callable[[bpy.types.NodeSocket, str], tuple[str, str] | None] = lambda _source, _kind: None


class InexpressibleError(MaterialXError):
    """Value no MaterialX node states, naming the node and why."""


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WRITING]


def value_writer(document: Document, live: LiveTree, frame: Frame, lost: Callable[[Faults], None], /) -> Callable[[Input, str], Operand | None]:
    """Returns a function that writes a term once and answers it as a MaterialX type, or nothing for an input left to its default.

    A value MaterialX cannot state is baked over the object where the frame can, else its input keeps the value typed on the socket. Either is reported.
    """
    defined: dict[str, NodeDef] = {}

    def refused(expr: Expr, cause: str, /) -> InexpressibleError:
        return InexpressibleError(live.places.get(expr.occurrence, rna_definition(expr.kind).name), cause)

    @cache
    def replaced(term: Expr, kind: str, cause: str, /) -> Operand | None:
        tap = live.taps[term]
        place = live.places[term.occurrence]
        if (sampled := frame.baked(tap.source, kind)) is not None:
            file, chart = sampled
            lost(Fault.of(TextureReason.BAKED, place, cause, member=tap.source.name))
            network = Network(document)
            stored = {"float": "float", "color3": "color3"}.get(kind, "vector3")
            image = network.node("image", stored, place, file=file, texcoord=chart_coordinates(network, chart), uaddressmode="clamp", vaddressmode="clamp")
            if stored == "color3":
                Network.stated(image, "file").setColorSpace("lin_rec709")
            return image
        lost(Fault.of(TextureReason.OMITTED, place, cause, member=f"its link to {tap.target.name}"))
        return None if tap.target.hide_value else constant_operand(tuple(tap.target.default_value) if hasattr(tap.target.default_value, "__len__") else tap.target.default_value, kind)

    def chart_coordinates(network: Network, name: str, /) -> Node:
        return network.node("geompropvalue", "vector2", name, geomprop=name) if name else network.node("texcoord", "vector2")

    def scoped(network: Network, parameters: Mapping[str, PyMaterialXCore.Input] | None = None, /) -> Callable[[Input, str], Operand | None]:
        """Writes into the document, or into the graph of a definition that reads its inputs."""

        def value(term: Input, kind: str, /) -> Operand | None:
            match term:
                case None:
                    return None
                case Expr():
                    try:
                        held = placed(term.occurrence, str(term.socket), term.socket_type)
                    except InexpressibleError as cause:
                        if parameters is not None or term not in live.taps:
                            raise
                        held = replaced(term, kind, str(cause.args[-1]))
                    return converted(network, held, kind) if held is not None else None
                case _:
                    return constant_operand(term, kind)

        def node(category: str, kind: str, name: str = "", /, **inputs: Operand | None) -> Node:
            return network.node(category, kind, name, **{key: held for key, held in inputs.items() if held is not None})

        def coordinates(term: Input, /) -> Operand | None:
            return value(term, "vector2") if term is not None else chart(frame.primary) if frame.primary else None

        @cache
        def chart(name: str, /) -> Node:
            return chart_coordinates(network, name)

        def direction(name: str, /) -> Node:
            return node("transformvector", "vector3", name, **{"in": node("geompropvalue", "vector3", name, geomprop=name)}, fromspace="object", tospace="world")

        @cache
        def placed(source: Expr, socket: str, shape: type[bpy.types.NodeSocket], /) -> Operand | None:
            expr = source.at(int(socket) if socket.isdigit() else socket, shape)
            label = live.places.get(expr.occurrence, "").rpartition(" > ")[2]
            terms = {str(address): term for address, term in expr.inputs}
            row = tuple(terms.values())
            settings = expr.members

            match expr.kind:
                case bpy.types.NodeGroupInput if parameters is not None:
                    return parameters[socket]
                case bpy.types.ShaderNodeValue | bpy.types.ShaderNodeRGB:
                    kind = SOCKET_KINDS[expr.socket_type]
                    return node("constant", kind, label, value=constant_operand(settings[OUTPUT_VALUE], kind))
                case bpy.types.ShaderNodeSeparateXYZ:
                    return node("extract", "float", label, **{"in": value(row[0], "vector3")}, index="XYZ".index(str(expr.socket)))
                case bpy.types.ShaderNodeSeparateColor if settings["mode"] in {"RGB", "HSV"}:
                    color = value(row[0], "color3")
                    channels = node("rgbtohsv", "color3", label, **{"in": color}) if settings["mode"] == "HSV" else color
                    return node("extract", "float", label, **{"in": channels}, index=_CHANNELS.index(str(expr.socket)))
                case bpy.types.ShaderNodeCombineColor if settings["mode"] == "HSV":
                    lanes = {f"in{index}": value(term, "float") for index, term in enumerate(row[:3], 1)}
                    return node("hsvtorgb", "color3", label, **{"in": node("combine3", "color3", label, **lanes)})
                case bpy.types.ShaderNodeRGBToBW:
                    return value(row[0], "float")
                case bpy.types.ShaderNodeNewGeometry if socket == "Incoming":
                    return node("multiply", "vector3", label, in1=node("viewdirection", "vector3", label, space="world"), in2=-1.0)
                case bpy.types.ShaderNodeTexImage:
                    return image(expr, terms.get("Vector"), label)
                case bpy.types.ShaderNodeUVMap:
                    return chart(frame.charts.get(str(settings["uv_map"]), str(settings["uv_map"])) or frame.primary)
                case bpy.types.ShaderNodeTexCoord if expr.socket == "UV":
                    return chart(frame.primary)
                case bpy.types.ShaderNodeTexCoord if expr.socket == "Generated":
                    if frame.bounds is None:
                        raise refused(expr, "Generated coordinates need the object the material is on")
                    corner, size = frame.bounds
                    position = Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector)
                    return value(vector_math("DIVIDE", vector_math("SUBTRACT", position, corner), size), "vector3")
                case bpy.types.ShaderNodeAttribute if settings["attribute_type"] == "GEOMETRY" and settings["attribute_name"]:
                    return attribute(str(settings["attribute_name"]), str(expr.socket), label)
                case bpy.types.ShaderNodeVertexColor if settings["layer_name"]:
                    return attribute(str(settings["layer_name"]), str(expr.socket), label)
                case bpy.types.ShaderNodeTangent if settings["direction_type"] == "UV_MAP":
                    return tangent(expr, str(settings["uv_map"]), label)
                case bpy.types.ShaderNodeVectorRotate if settings["rotation_type"] != "EULER_XYZ" and not settings["invert"] and terms.get("Center") in {None, (0.0, 0.0, 0.0)}:
                    mode = str(settings["rotation_type"])
                    axis = value(terms["Axis"], "vector3") if mode == "AXIS_ANGLE" else tuple(float(mode[0] == name) for name in "XYZ")
                    return node("rotate3d", "vector3", label, **{"in": value(terms["Vector"], "vector3")}, amount=value(product(terms["Angle"], -180.0 / pi), "float"), axis=axis)
                case bpy.types.ShaderNodeTexNoise if _is_plain(expr):
                    point, scale, detail, roughness, lacunarity, _ = row
                    flat = settings["noise_dimensions"] == "2D"
                    at = vector_math("SCALE", _GENERATED if point is None else point, scale)
                    where = {"texcoord": value(at, "vector2")} if flat else {"position": value(at, "vector3")}
                    return node("fractal2d" if flat else "fractal3d", "float", label, octaves=int(detail) + 1, lacunarity=value(lacunarity, "float"), diminish=value(roughness, "float"), **where)
                case bpy.types.ShaderNodeNormalMap if settings["space"] == "TANGENT" and settings["convention"] == "OPENGL" and row[0] == 1.0:
                    return normal_map(expr, row[1], label)
                case bpy.types.ShaderNodeBump:
                    return bump(expr, terms, label)
                case _:
                    pass
            if (operation := next((held for held in OPERATIONS if held.matches(expr)), None)) is not None:
                result = node(operation.category, operation.returns, label, **operation.fixed, **{name: value(term, kind) for name, term, kind in operation.read(row)})
                return positioned(result) if operation.category == "position" and operation.fixed["space"] == "world" else result
            return defined_node(expr, terms, label)

        def positioned(position: Node, /) -> Operand | None:
            """Restates a position in the world in Blender units."""
            gain = 1.0 if frame.scene_meters is None else frame.scene_meters / frame.meters_per_unit
            return position if gain == 1.0 else node("multiply", "vector3", "position_in_units", in1=position, in2=gain)

        def image(expr: Expr, at: Input, label: str, /) -> Operand | None:
            held = live.nodes[expr.occurrence]
            picture = held.image if isinstance(held, bpy.types.ShaderNodeTexImage) else None
            if picture is None:
                return constant_operand((0.0, 0.0, 0.0, 1.0), "color3") if expr.socket == "Color" else 1.0
            if expr.members["projection"] != "FLAT" or picture.source in {"SEQUENCE", "MOVIE", "VIEWER"} or (file := frame.image(picture)) is None:
                raise refused(expr, f"MaterialX reads no {str(expr.members['projection']).lower()} projection of a {picture.source.lower()} image")
            space = unwrap(picture.name, image_colorspace(picture, PyOpenColorIO.GetCurrentConfig()))
            address = MATERIALX_ADDRESS[str(expr.members["extension"])]
            sampled = pixels(
                file,
                "" if space.isData() else space.getInteropID() or space.getName(),
                address,
                "cubic" if expr.members["interpolation"] == "Smart" else str(expr.members["interpolation"]).lower(),
                at,
                label,
            )
            return node("extract", "float", f"{label} alpha", **{"in": sampled}, index=3) if expr.socket == "Alpha" else sampled

        @cache
        def pixels(file: str, space: str, address: str, interpolation: str, at: Input, label: str, /) -> Node:
            made = node("image", "color4" if space else "vector4", label, file=file, texcoord=coordinates(at), uaddressmode=address, vaddressmode=address, filtertype=interpolation)
            if space:
                Network.stated(made, "file").setColorSpace(materialx_space(space))
            return made

        def attribute(name: str, socket: str, label: str, /) -> Operand | None:
            match socket:
                case "Alpha":
                    return node("extract", "float", label, **{"in": node("geompropvalue", "color4", label, geomprop=name)}, index=3)
                case "Fac" | "Factor":
                    return node("geompropvalue", "float", label, geomprop=name)
                case "Vector":
                    return node("geompropvalue", "vector3", label, geomprop=name)
                case _:
                    return node("geompropvalue", "color3", label, geomprop=name)

        def tangent(expr: Expr, chart_name: str, label: str, /) -> Operand | None:
            held = frame.charts.get(chart_name, chart_name)
            if not chart_name or held == frame.primary:
                return node("tangent", "vector3", label, space="world")
            if (names := frame.tangents(held)) is None:
                raise refused(expr, f"The receiving mesh holds no tangents of {chart_name}")
            return node("normalize", "vector3", label, **{"in": direction(names[0])})

        def normal_frame(expr: Expr, label: str, /) -> dict[str, Operand]:
            """Connects the tangents of a UV map that is not drawn by default."""
            name = str(expr.members.get("uv_map", ""))
            held = frame.charts.get(name, name)
            if not name or held == frame.primary:
                return {}
            if (names := frame.tangents(held)) is None:
                lost(Fault.of(TextureReason.APPROXIMATED, label, "It turns with the default UV map instead", member=f"the tangents of {name}"))
                return {}
            along, across = map(direction, names)
            unit = node("normalize", "vector3", label, **{"in": along})
            cross = node("crossproduct", "vector3", label, in1=node("normal", "vector3", space="world"), in2=unit)
            hand = node("sign", "float", label, **{"in": node("dotproduct", "float", label, in1=cross, in2=across)})
            return {"tangent": unit, "bitangent": node("multiply", "vector3", label, in1=cross, in2=hand)}

        def normal_map(expr: Expr, color: Input, label: str, /) -> Node:
            made = node("normalmap", "vector3", label, **{"in": value(color, "vector3")}, **normal_frame(expr, label))
            remember(made, expr.members, ("uv_map", "base"))
            return made

        def bump(expr: Expr, terms: Mapping[str, Input], label: str, /) -> Node:
            """Turns a height in Blender units into the slope of one texture repeat."""
            density = frame.densities.get(frame.primary, 1.0)
            if frame.primary not in frame.densities:
                lost(Fault.of(TextureReason.APPROXIMATED, label, "Its slope is right where the texture repeats once a unit", member="the depth of the relief"))
            strength = value(product(terms["Strength"], SLOPE_GAIN * density), "float")
            distance = value(product(terms["Distance"], -1.0 if expr.members["invert"] else 1.0), "float")
            height = node("heighttonormal", "vector3", label, **{"in": value(terms["Height"], "float"), "scale": strength, "texcoord": chart(frame.primary) if frame.primary else None})
            height.setAttribute("blender_density", repr(density))
            made = node("normalmap", "vector3", label, **{"in": height, "scale": distance, "normal": value(terms.get("Normal"), "vector3")})
            made.setAttribute("blender_filter_width", str(terms["Filter Width"]))
            return made

        def defined_node(expr: Expr, terms: Mapping[str, Input], label: str, /) -> Node:
            """Places a definition of this document for a node MaterialX states as several, which reads back as the node it was."""
            composite = COMPOSITES.get(expr.kind)
            title = rna_definition(expr.kind).name
            if composite is None:
                raise refused(expr, f"MaterialX has no node like {title}")
            given = {name: _GENERATED if term is None and name == "Vector" and "Tex" in expr.kind.__name__ else term for name, term in terms.items()}
            settled = {name: given[name] for name in composite.settled if name in given and not isinstance(given[name], Expr)}
            linked = {name: term for name, term in given.items() if name not in settled and term is not None}
            shapes = {name: _shape_of(term) for name, term in linked.items()}
            entries = {name: Expr(kind=bpy.types.NodeGroupInput, socket=name, socket_type=shape) for name, shape in shapes.items()}
            content = expr.content.to_optional()
            body = composite.body(Port(settings=expr.members, inputs={name: settled.get(name, entries.get(name)) for name in given}, content=content, socket=str(expr.socket)))
            if body is None:
                raise refused(expr, f"MaterialX states no {title} with these settings")
            kind = SOCKET_KINDS[expr.socket_type]
            recorded = {
                "blender_node": rna_definition(expr.kind).identifier,
                "blender_socket": str(expr.socket),
                "blender_members": _encoded(expr.members),
                "blender_inputs": _encoded(settled),
                **({"blender_content": _encoded(content)} if content is not None else {}),
            }
            name = f"{title.lower().replace(' ', '_').replace('/', '_')}_{content_hash(NodeDef, _encoded((recorded, sorted((name, SOCKET_KINDS[shape]) for name, shape in shapes.items()))).encode()).hex()[:8]}"
            if name not in defined:
                defined[name] = definition(name, title, kind, recorded, {key: SOCKET_KINDS[shape] for key, shape in shapes.items()}, body)
            ports = {port.getAttribute("blender_socket"): port for port in defined[name].getActiveInputs()}
            made = network.graph.addNode(name, network.graph.createValidChildName(label or name), kind)
            for key, term in linked.items():
                if (held := value(term, ports[key].getType())) is not None:
                    network.connect(made, ports[key], held)
            return made

        return value

    def definition(name: str, title: str, kind: str, recorded: Mapping[str, str], ports: Mapping[str, str], body: Input, /) -> NodeDef:
        made = document.addNodeDef(f"ND_{name}", kind, name)
        made.setAttribute("uiname", title)
        for key, text in recorded.items():
            made.setAttribute(key, text)
        entries: dict[str, PyMaterialXCore.Input] = {}
        for key, shape in ports.items():
            port = made.addInput(made.createValidChildName(key.lower()), shape)
            port.setValueString(", ".join(("0.0",) * component_count(shape)))
            port.setAttribute("uiname", key)
            port.setAttribute("blender_socket", key)
            entries[key] = port
        graph = document.addNodeGraph(f"NG_{name}")
        graph.setNodeDefString(made.getName())
        inside = Network(graph)
        match scoped(inside, entries)(body, kind):
            case Node() as result:
                graph.addOutput("out", kind).setConnectedNode(result)
            case result:
                graph.addOutput("out", kind).setConnectedNode(inside.node("dot", kind, **{"in": result}))
        return made

    return scoped(Network(document))


def remember(node: Node, members: Mapping[object, Value], names: tuple[str, ...], /) -> None:
    """Keeps settings of the Blender node that the MaterialX node has no input for."""
    if held := {name: members[name] for name in names if name in members}:
        node.setAttribute("blender_members", _encoded(held))


def converted(network: Network, operand: Operand, kind: str, /) -> Operand:
    """Turns a value into another MaterialX type the way Blender links one socket to another."""
    if not isinstance(operand, Node | PyMaterialXCore.Input):
        return constant_operand(operand, kind)
    match operand.getType(), kind:
        case source, target if source == target:
            return operand
        case "color3" | "color4" as source, "float":
            color = operand if source == "color3" else network.node("convert", "color3", **{"in": operand})
            return network.node("dotproduct", "float", in1=network.node("convert", "vector3", **{"in": color}), in2=luma())
        case "vector4", "float":
            return converted(network, network.node("convert", "color3", **{"in": operand}), "float")
        case "vector3", "float":
            return network.node("dotproduct", "float", in1=operand, in2=(1.0 / 3.0,) * 3)
        case _:
            return network.node("convert", kind, **{"in": operand})


def constant_operand(value: object, kind: str, /) -> Operand:
    """Restates a socket's own value as a MaterialX type, colors in linear Rec.709."""
    channels = tuple(map(float, value)) if isinstance(value, tuple) else None
    match kind:
        case "boolean":
            return bool(value)
        case "string" | "filename":
            return str(value)
        case "integer":
            return int(numpy.mean(value))
        case "float" if channels is None:
            return float(value)
        case "float" if len(channels) == 4:
            return float(numpy.dot(channels[:3], luma()))
        case "float":
            return float(numpy.mean(channels))
        case _:
            width = component_count(kind)
            lanes = (float(value),) * width if channels is None else (*channels, 0.0, 1.0)[:width]
            return (*rec709(lanes[:3]), *lanes[3:]) if kind.startswith("color") else lanes


@cache
def rec709(color: tuple[float, ...], /) -> tuple[float, ...]:
    """Converts a color from Blender's working space."""
    return tuple(unwrap(color, space_processor(PyOpenColorIO.GetCurrentConfig(), working_space(), REC709_SCENE)).applyRGB(list(color)))


@cache
def luma() -> tuple[float, float, float]:
    """Weighs channels as Blender reads a color as a number."""
    red, green, blue = PyOpenColorIO.GetCurrentConfig().getDefaultLumaCoefs()
    return red, green, blue


def materialx_space(space: str, /) -> str:
    """Names a color space as MaterialX's own color management does, by its interchange identifier."""
    return _SPACES.get(space, space)


def interchange_space(space: str, /) -> str:
    """Names a color space of a document by its interchange identifier, numbers as data and nothing for one it leaves open."""
    match space:
        case "" | "none" | "auto":
            return ""
        case "raw" | "data":
            return PyOpenColorIO.ROLE_DATA
        case _:
            return next((name for name, held in _SPACES.items() if held == space), space)


def _is_plain(expr: Expr, /) -> bool:
    """Whether noise is the plain sum of octaves MaterialX has a node for."""
    detail, distortion = (tuple(term for _, term in expr.inputs)[index] for index in (-4, -1))
    settings = expr.members
    return settings["noise_type"] == "FBM" and settings["noise_dimensions"] in {"2D", "3D"} and not settings["normalize"] and distortion == 0.0 and isinstance(detail, float) and detail.is_integer()


def _shape_of(term: Input, /) -> type[bpy.types.NodeSocket]:
    match term:
        case Expr(socket_type=shape):
            return shape
        case tuple():
            return bpy.types.NodeSocketColor if len(term) == 4 else bpy.types.NodeSocketVector
        case _:
            return bpy.types.NodeSocketFloat


def _encoded(value: object, /) -> str:
    return msgspec.json.encode(value, enc_hook=lambda held: held.to_optional() if hasattr(held, "to_optional") else dict(held), order="deterministic").decode()


# --- [READING]


class HeightField(Struct, frozen=True):
    """Height waiting for the normal map that turns it into a bump."""

    height: Input
    strength: Input


class Widths(Struct, frozen=True):
    """Both widths of a highlight, still as the roughness and stretch they come from.

    Attributes:
        roughness: Geometric mean of both widths, as Blender's shaders state it.
        stretch: Share of the wider width the squared narrower one lacks.
    """

    roughness: Input[float]
    stretch: Input[float]


class PortValue(Struct, frozen=True):
    """A value read from a document.

    Attributes:
        value: Expression, literal, height waiting for its normal map, or widths of a highlight.
        components: Scalar components where the expression alone loses one.
        coordinates: UV charts the value places, an empty name for the active one and `None` for any other origin.
        samples: UV charts of the images the value reads.
        encoding: Color space of a file name.
        unit: MaterialX unit of distance.
    """

    value: Input | HeightField | Widths
    components: tuple[Input[float], ...] = ()
    coordinates: frozenset[str | None] = frozenset()
    samples: frozenset[str | None] = frozenset()
    encoding: str = ""
    unit: str = ""

    @property
    def term(self) -> Input:
        """Expression or literal, refusing a height outside a normal map."""
        match self.value:
            case HeightField():
                raise MaterialXError("heighttonormal", "Blender turns a height into a normal only at its normalmap")
            case Widths():
                return combine_xyz(*self.components)
            case value:
                return value

    def channel(self, index: int, /) -> Input[float]:
        """Reads one scalar component."""
        match self.term, index:
            case _, position if position < len(self.components):
                return self.components[position]
            case Expr(socket_type=bpy.types.NodeSocketColor) as term, position if position < 3:
                return term[_CHANNELS[position]]
            case Expr(socket_type=bpy.types.NodeSocketVector) as term, position if position < 3:
                return term[("X", "Y", "Z")[position]]
            case tuple(components), position if position < len(components):
                return components[position]
            case (Expr() | float() | int()) as term, 0:
                return term
            case _:
                raise MaterialXError("missing MaterialX component", index)


class Scene(Struct, frozen=True, kw_only=True):
    """Blender scene and mesh a document is read into.

    Attributes:
        meters_per_unit: Length of one Blender unit.
        scene_meters: Meters in one unit of the scene the document comes from, `None` where it is one Blender unit.
        lengths: Meters in a length of OpenPBR without a unit, `None` where its own unit holds.
        charts: UV maps of the receiving mesh.
        density: Repeats of the drawn UV map along one Blender unit of the mesh.
        white_luminance: Light in cd/m² that Blender renders as 1.
        load: Declares the image at a path with its color space.
        lost: Takes what Blender could not hold.
    """

    meters_per_unit: float
    scene_meters: float | None = None
    lengths: float | None = None
    charts: frozenset[str] = frozenset()
    density: float = 1.0
    white_luminance: float = REFERENCE_WHITE
    load: Callable[[str, ImageSettings], FileImage]
    lost: Callable[[Faults], None]

    def distance(self, value: PortValue, target: float, default: str = "", /) -> Input:
        """Restates an authored length, `target` being the meters in one unit of the result."""
        units = length_units()
        plain = target if self.scene_meters is None else self.scene_meters
        meters = units[value.unit] if value.unit else plain if not default else self.lengths if self.lengths is not None and default == "centimeter" else units[default]
        match value.term, meters / target:
            case term, 1.0:
                return term
            case (Expr(socket_type=bpy.types.NodeSocketVector) | tuple()) as term, factor:
                return vector_math("SCALE", term, factor)
            case term, factor:
                return product(term, factor)


type Inputs = Mapping[str, PortValue]


def value_reader(scene: Scene, closure: Callable[[str, str, Inputs, Node], Input], /) -> Callable[[Document | NodeGraph], Callable[[PortElement], PortValue]]:
    """Returns a reader of the values in a document, sending nodes that shade to `closure` with their category, output type and inputs."""
    search = search_path()
    config = PyOpenColorIO.GetCurrentConfig()

    def literal(port: PortElement, /) -> PortValue:
        kind, value = port.getType(), port.getValue()
        match value:
            case None if isinstance(port, PyMaterialXCore.Input) and port.getDefaultGeomPropString() == "UV0":
                return PortValue(uv_frame("")[0], coordinates=frozenset(("",)))
            case None | "" if kind in CLOSURES:
                return PortValue(None)
            case None | bool() | int() | float():
                return PortValue(value, unit=port.getUnit() or port.getActiveUnit())
            case str():
                return PortValue(resolved_filename(port, search) if kind == "filename" else value, encoding=port.getActiveColorSpace())
            case _:
                channels = tuple(map(float, numpy.asarray(value, dtype=numpy.float64)))
                space = interchange_space(port.getActiveColorSpace()) if kind.startswith("color") else ""
                if space not in {"", PyOpenColorIO.ROLE_DATA}:
                    channels = (*unwrap(space, space_processor(config, space, working_space())).applyRGB(list(channels[:3])), *channels[3:])
                return PortValue((*channels, 0.0) if len(channels) == 2 else (*channels, 1.0) if kind == "color3" else channels, unit=port.getUnit() or port.getActiveUnit())

    def translated(node: Node, declaration: NodeDef, output: Output, operand: Callable[[PyMaterialXCore.Input], PortValue], /) -> PortValue:
        category, kind, place = declaration.getNodeString(), output.getType(), node.getNamePath()
        ports = {port.getName(): port for port in declaration.getActiveInputs()}

        def read(port: PyMaterialXCore.Input, /) -> PortValue:
            """Reads an input, or its default where Blender holds nothing like the value behind it."""
            try:
                return operand(port)
            except MaterialXError as cause:
                scene.lost(Fault.of(TextureReason.OMITTED, place, ". ".join(map(str, cause.args)), member=f"what feeds {port.getName()}"))
                return literal(port)

        if original := declaration.getAttribute("blender_node"):
            return restored(declaration, original, {name: read(port) for name, port in ports.items() if node.getInput(name) is not None})
        implementation = declaration.getImplementation()
        if declaration.getDocument().getDataLibrary() is not None and isinstance(implementation, NodeGraph):
            return expanded(implementation, output, {name: cache(partial(read, port)) for name, port in ports.items()})
        inputs = {name: read(port) for name, port in ports.items()}
        if kind in CLOSURES:
            return PortValue(closure(category, kind, inputs, node))
        widths = {name: component_count(port.getType()) for name, port in ports.items()}
        if (special := READERS.get(category)) is not None and (value := special(scene, node, kind, inputs)) is not None:
            return value
        try:
            return calculated(category, output.getName(), kind, inputs, widths)
        except MaterialXError:
            if not isinstance(implementation, NodeGraph):
                raise
        return expanded(implementation, output, {name: partial(lambda held: held, held) for name, held in inputs.items()})

    def expanded(graph: NodeGraph, output: Output, inputs: Mapping[str, Callable[[], PortValue]], /) -> PortValue:
        return reader(graph, lambda name: inputs[name]())(selected_output(graph, output.getName()))

    def reader(scope: Document | NodeGraph, interface: Callable[[str], PortValue] | None = None, /) -> Callable[[PortElement], PortValue]:
        return graph_values(scope, translated, literal, interface=interface, connection=lambda port, value: msgspec.structs.replace(value, unit=port.getUnit()) if port.getUnit() else value)

    return reader


def restored(declaration: NodeDef, original: str, inputs: Inputs, /) -> PortValue:
    """Places the Blender node a definition was written from, with the inputs its instance states."""
    kind = getattr(bpy.types, original)
    settings = msgspec.json.decode(declaration.getAttribute("blender_members"))
    settled = msgspec.json.decode(declaration.getAttribute("blender_inputs"))
    sockets = {port.getName(): port.getAttribute("blender_socket") for port in declaration.getActiveInputs()}
    content = declaration.getAttribute("blender_content")
    shape = {name: held for held, name in SOCKET_KINDS.items() if held not in {bpy.types.NodeSocketInt, bpy.types.NodeSocketBool}}[declaration.getActiveOutputs()[0].getType()]
    return PortValue(
        Expr(
            kind=kind,
            members={name: tuple(value) if isinstance(value, list) else value for name, value in settings.items()},
            inputs=(*((sockets[name], value.term) for name, value in inputs.items() if value.term is not None), *settled.items()),
            content=option.of_optional(msgspec.json.decode(content, type=CONTENTS[kind], dec_hook=lambda _, held: option.of_optional(held)) if content else None),
            socket=declaration.getAttribute("blender_socket"),
            socket_type=shape,
        ),
        coordinates=frozenset((None,)),
        samples=frozenset(chain.from_iterable(value.samples for value in inputs.values())),
    )


# --- [TEXTURES]


def sampled_image(scene: Scene, node: Node, kind: str, inputs: Inputs, /) -> PortValue:
    """Samples one image file through its own UV coordinates and color space."""
    file, coordinates, border = (inputs[key] for key in ("file", "texcoord", "default"))
    across, down = (inputs[key].term if key in inputs else "periodic" for key in ("uaddressmode", "vaddressmode"))
    width, color, path = component_count(kind), kind.startswith("color"), file.term
    if across != down or any(inputs[key].term not in {"", None} for key in ("layer", "framerange") if key in inputs):
        raise MaterialXError(node.getNamePath(), "Blender repeats an image alike in both directions and reads neither layers nor frames")
    if not path:
        return border
    space = interchange_space(file.encoding) if color else PyOpenColorIO.ROLE_DATA
    known = named_space(PyOpenColorIO.GetCurrentConfig(), space).map(PyOpenColorIO.ColorSpace.getName) if space else NOTHING
    if space and known.is_none():
        raise MaterialXError(node.getNamePath(), "Blender's color configuration has no space", space)
    if across == "constant" and any(border.channel(index) != 0.0 for index in range(width)):
        scene.lost(Fault.of(TextureReason.APPROXIMATED, node.getNamePath(), "Blender surrounds a clipped image with black", member="its border"))
    texture = image_texture(
        scene.load(str(path), ImageSettings(colorspace=known.to_optional(), alpha_mode="CHANNEL_PACKED")),
        uv_frame("")[0] if coordinates.term is None else coordinates.term,
        members={"extension": ADDRESS_MODES[str(across)][0], "interpolation": IMAGE_INTERPOLATION[str(inputs["filtertype"].term)]},
    )
    channels = (*(texture[name] for name in _CHANNELS), texture.at("Alpha"))
    charts = frozenset(("",)) if coordinates.term is None else coordinates.coordinates or frozenset((None,))
    return PortValue(texture if color else packed(channels[:width], color=False).value, channels[:width] if width != 3 or not color else (), coordinates=frozenset((None,)), samples=charts)


def tiled_image(scene: Scene, node: Node, kind: str, inputs: Inputs, /) -> PortValue:
    """Places a repeating image by its tiling and by the size it has against the size of one UV tile."""
    tiling, offset, size, tile = (inputs[key].term for key in ("uvtiling", "uvoffset", "realworldimagesize", "realworldtilesize"))
    if not all(isinstance(term, tuple) for term in (tiling, offset, size, tile)):
        raise MaterialXError(node.getNamePath(), "linked tile sizes")
    units = length_units()
    ratio = tuple(units[inputs["realworldtilesize"].unit or "meter"] * across / (units[inputs["realworldimagesize"].unit or "meter"] * image) for across, image in zip(tile[:2], size[:2], strict=True))
    scale = tuple(repeat * share for repeat, share in zip(tiling[:2], ratio, strict=True))
    shift = tuple(-moved * share for moved, share in zip(offset[:2], ratio, strict=True))
    return sampled_image(scene, node, kind, {**inputs, "texcoord": placed_chart(inputs["texcoord"], scale=scale, location=shift)})


def placed_chart(coordinates: PortValue, /, *, scale: tuple[float, ...], location: tuple[float, ...] = (0.0, 0.0), turn: float = 0.0) -> PortValue:
    """Moves UV coordinates with one Mapping node, or leaves them where nothing moves."""
    if numpy.allclose((*scale, *location, turn), (1.0, 1.0, 0.0, 0.0, 0.0), atol=1e-7):
        return coordinates
    at = uv_frame("")[0] if coordinates.term is None else coordinates.term
    mapping = Expr(
        kind=bpy.types.ShaderNodeMapping,
        inputs=(("Vector", at), ("Location", (*location, 0.0)), ("Rotation", (0.0, 0.0, turn)), ("Scale", (*scale, 1.0))),
        members={"vector_type": "POINT"},
        socket="Vector",
        socket_type=bpy.types.NodeSocketVector,
    )
    return PortValue(mapping, coordinates=coordinates.coordinates or frozenset(("",)))


def widths(_scene: Scene, _node: Node, _kind: str, inputs: Inputs, /) -> PortValue:
    """Keeps the roughness and stretch behind both widths of a highlight for the shader that reads them."""
    roughness, stretch = inputs["roughness"].term, inputs["anisotropy"].term
    square = product(roughness, roughness)
    if stretch == 0.0:
        return PortValue(Widths(roughness, 0.0), (square, square))
    aspect = arithmetic("SQRT", arithmetic("SUBTRACT", 1.0, stretch))
    return PortValue(Widths(roughness, stretch), (arithmetic("DIVIDE", square, aspect), product(square, aspect)))


def placed_2d(_scene: Scene, _node: Node, _kind: str, inputs: Inputs, /) -> PortValue | None:
    """Reads a placement that scales, turns and then moves as one Mapping node."""
    pivot, scale, angle, offset, order = (inputs[key].term for key in ("pivot", "scale", "rotate", "offset", "operationorder"))
    if order != 0 or not all(isinstance(term, tuple) for term in (pivot, scale, offset)) or not isinstance(angle, int | float):
        return None
    turn = -radians(angle)
    grown = tuple(1.0 / lane for lane in scale[:2])
    x, y = (center * gain for center, gain in zip(pivot[:2], grown, strict=True))
    moved = (pivot[0] - offset[0] - (x * cos(turn) - y * sin(turn)), pivot[1] - offset[1] - (x * sin(turn) + y * cos(turn)))
    return placed_chart(inputs["texcoord"], scale=grown, location=moved, turn=turn)


def attribute(scene: Scene, _node: Node, kind: str, inputs: Inputs, /) -> PortValue | None:
    """Reads a UV map the mesh holds, or any other property as a geometry attribute."""
    name, size, color = inputs["geomprop"].term, component_count(kind), kind.startswith("color")
    if not isinstance(name, str) or not name or not (0 < size < 4 or color):
        return None
    if kind == "vector2" and name in scene.charts:
        return PortValue(uv_frame(name)[0], coordinates=frozenset((name,)))
    held = geometry_attribute(name, bpy.types.NodeSocketColor if color else bpy.types.NodeSocketFloat if size == 1 else bpy.types.NodeSocketVector)
    components = (*map(PortValue(held).channel, range(3)), held.at("Alpha", bpy.types.NodeSocketFloat)) if size == 4 else ()
    return PortValue(held, components, coordinates=frozenset((None,)))


def noise(scene: Scene, node: Node, kind: str, inputs: Inputs, /) -> PortValue | None:
    """Places Noise Texture for the noises both hosts compute alike, and a noise of the same kind for the rest."""
    category = node.getCategory()
    flat = category.endswith("2d")
    at = inputs["texcoord" if flat else "position"]
    point = at.term if at.term is not None else uv_frame("")[0] if flat else Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector)
    octaves = inputs["octaves"].term if "octaves" in inputs else 1
    if not isinstance(octaves, int | float) or category[:-2] not in {"fractal", "noise"}:
        return None
    made = fractal(
        point, max(int(octaves), 1), inputs["diminish"].term if "diminish" in inputs else 0.5, inputs["lacunarity"].term if "lacunarity" in inputs else 2.0, dimensions="2D" if flat else "3D"
    )
    pivot = inputs["pivot"].term if "pivot" in inputs else 0.0
    if component_count(kind) > 1:
        scene.lost(Fault.of(TextureReason.APPROXIMATED, node.getNamePath(), "Its channels after the first follow another pattern", member="the colors of its noise"))
        made = made.at("Color", bpy.types.NodeSocketColor)
        lanes = tuple(
            arithmetic("ADD", product(made[channel], PortValue(inputs["amplitude"].value).channel(index if component_count(kind) == 3 and isinstance(inputs["amplitude"].term, tuple) else 0)), pivot)
            for index, channel in enumerate(_CHANNELS)
        )
        return packed(lanes[: min(component_count(kind), 3)], color=kind.startswith("color"))
    return PortValue(arithmetic("ADD", product(made, inputs["amplitude"].term), pivot), coordinates=frozenset((None,)))


def position(scene: Scene, _node: Node, _kind: str, inputs: Inputs, /) -> PortValue | None:
    """Reads a position in the world in units of the scene it comes from."""
    if inputs["space"].term != "world" or scene.scene_meters in {None, scene.meters_per_unit}:
        return None
    held = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    return PortValue(vector_math("SCALE", held, scene.meters_per_unit / scene.scene_meters), coordinates=frozenset((None,)))


# --- [NORMALS]


def height_field(scene: Scene, node: Node, _kind: str, inputs: Inputs, /) -> PortValue | None:
    """Keeps a height sampled over the drawn chart for the normal map that reads it."""
    if (coordinates := inputs["texcoord"]).term is not None and coordinates.coordinates != frozenset(("",)):
        return None
    density = float(node.getAttribute("blender_density") or scene.density)
    return PortValue(HeightField(inputs["in"].term, product(inputs["scale"].term, 1.0 / (SLOPE_GAIN * density))))


def normal_vector(_scene: Scene, node: Node, _kind: str, inputs: Inputs, /) -> PortValue:
    """Reads a bump, a tangent-space normal on the chart of its image, or a normal in a frame of its own."""
    sample, scale = inputs["in"], inputs["scale"]
    tangent, bitangent, normal = authored = tuple(inputs[axis].term for axis in ("tangent", "bitangent", "normal"))
    unidentified = frozenset((None,))
    if isinstance(sample.value, HeightField):
        width = node.getAttribute("blender_filter_width")
        return PortValue(bump(sample.value.height, distance=scale.term, strength=sample.value.strength, normal=normal, filter_width=float(width) if width else None), coordinates=unidentified)
    stated = msgspec.json.decode(node.getAttribute("blender_members") or "{}", type=dict[str, str])
    charts = tuple(chart for chart in sample.samples if chart is not None)
    chart = stated.get("uv_map") or (charts[0] if len(charts) == 1 else "")
    along, across = scale.channel(0), scale.channel(1) if isinstance(scale.term, tuple) or scale.components else scale.channel(0)
    if stated or authored == (None, None, None):
        plain = along == across == 1.0
        encoded = sample.term if plain else vector_math("MULTIPLY_ADD", vector_math("SUBTRACT", sample.term, (0.5, 0.5, 1.0)), combine_xyz(along, across, 1.0), (0.5, 0.5, 1.0))
        return PortValue(tangent_normal(encoded, uv_map=chart, base=msgspec.convert(stated["base"], Literal["ORIGINAL", "DISPLACED"]) if "base" in stated else None), coordinates=unidentified)
    signed = PortValue(vector_math("MULTIPLY_ADD", sample.term, (2.0, 2.0, 2.0), (-1.0, -1.0, -1.0)))
    axes = (
        tangent if tangent is not None else frame_axis("tangent", chart),
        bitangent if bitangent is not None else frame_axis("bitangent", chart),
        normal if normal is not None else frame_axis("normal"),
    )
    turned = (vector_math("SCALE", axis, product(signed.channel(index), gain)) for index, (axis, gain) in enumerate(zip(axes, (along, across, 1.0), strict=True)))
    return PortValue(vector_math("NORMALIZE", reduce(partial(vector_math, "ADD"), turned)), coordinates=unidentified)


def frame_axis(axis: str, chart: str = "", /) -> Expr:
    """Reads the shading normal, or the tangent or bitangent of a UV map."""
    match axis:
        case "normal":
            return Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)
        case "tangent":
            return uv_frame(chart)[1]
        case _:
            return tangent_normal((0.5, 1.0, 0.5, 1.0), uv_map=chart)


# --- [ARITHMETIC]


def packed(components: tuple[Input[float], ...], /, *, color: bool) -> PortValue:
    """Combines scalars into a vector or color, keeping each one readable."""
    match components:
        case (value,):
            return PortValue(value)
        case (Expr(kind=bpy.types.ShaderNodeSeparateXYZ | bpy.types.ShaderNodeSeparateColor, inputs=((_, source),)) as first, Expr(), Expr()) if _is_whole(first, components):
            return PortValue(source)
        case (x, y):
            return PortValue(combine_xyz(x, y), components)
        case (x, y, z) | (x, y, z, _):
            return PortValue(combine_color(x, y, z, *components[3:]) if color else combine_xyz(x, y, z), components)
        case _:
            raise MaterialXError("unsupported MaterialX width", len(components))


def _is_whole(first: Expr, components: tuple[Input[float], ...], /) -> bool:
    """Whether three scalars are the lanes of one vector or RGB color, in order."""
    names = ("X", "Y", "Z") if first.kind is bpy.types.ShaderNodeSeparateXYZ else _CHANNELS
    source = first.inputs[0][1]
    alike = all(isinstance(lane, Expr) and lane.kind is first.kind and lane.inputs[0][1] is source for lane in components)
    return alike and first.members.get("mode", "RGB") == "RGB" and tuple(lane.socket for lane in components) == names and isinstance(source, Expr)


def calculated(category: str, output: str, kind: str, inputs: Inputs, widths: Mapping[str, int], /) -> PortValue:
    """Places the Blender node that computes an operation, or one for each channel."""
    size, color = component_count(kind), kind.startswith("color")
    terms = {name: value.term for name, value in inputs.items()}
    carriers = tuple(inputs[name] for name in _CARRIED.get(category, inputs) if name in inputs)
    origins = {name: frozenset(chain.from_iterable(getattr(value, name) for value in carriers)) for name in ("coordinates", "samples")}

    def carried(value: PortValue, /) -> PortValue:
        return msgspec.structs.replace(value, **origins)

    channel = component_index(category, output, widths.get("in", 0), index=terms.get("index"))
    match category, terms:
        case "constant", _:
            return inputs["value"]
        case ("dot", _):
            return inputs["in"]
        case _, _ if channel is not None:
            return carried(PortValue(inputs["in"].channel(channel)))
        case (("combine2" | "combine3" | "combine4"), _):
            return carried(packed(tuple(value.channel(0) for value in inputs.values()), color=color))
        case "switch", {"which": (int() | float()) as selection}:
            return inputs.get(f"in{int(selection) + 1}", inputs["in1"])
        case "convert", _ if widths["in"] == size == 1:
            return carried(PortValue(bool(terms["in"]) if kind == "boolean" and not isinstance(terms["in"], Expr) else terms["in"]))
        case "convert", _:
            source = inputs["in"]
            lanes = (source.channel(0),) * size if widths["in"] == 1 else tuple(source.channel(index) if index < widths["in"] else float(index == 3) for index in range(size))
            whole = size == 3 and widths["in"] >= 3 and not source.components
            return carried(PortValue(source.term) if whole and isinstance(source.term, Expr) else packed(lanes, color=color))
        case "texcoord", {"index": 0}:
            return PortValue(uv_frame("")[0], coordinates=frozenset(("",)))
        case (("tangent" | "bitangent"), {"space": str(space), "index": 0}):
            held = frame_axis(category)
            return PortValue(held if space == "world" else shading_vector(held, vector_type="VECTOR", to="OBJECT"), coordinates=frozenset((None,)))
        case "viewdirection", {"space": "world"}:
            return PortValue(vector_math("SCALE", Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Incoming", socket_type=bpy.types.NodeSocketVector), -1.0), coordinates=frozenset((None,)))
        case (("rotate2d" | "rotate3d"), _):
            value, clockwise, *axis = terms.values()
            return carried(PortValue(vector_rotate(value, product(clockwise, -pi / 180.0), *axis)))
        case "rgbtohsv", _:
            source = Expr.of(bpy.types.ShaderNodeSeparateColor, terms["in"], members={"mode": "HSV"})
            return carried(packed(tuple(source.at(name, bpy.types.NodeSocketFloat) for name in _CHANNELS), color=True))
        case "hsvtorgb", _:
            lanes = tuple(map(inputs["in"].channel, range(3)))
            return carried(PortValue(Expr.of(bpy.types.ShaderNodeCombineColor, *lanes, members={"mode": "HSV"}, socket_type=bpy.types.NodeSocketColor)))
        case _:
            pass
    wide = "vector3" if kind in {"vector2", "color3"} else kind
    for returns in dict.fromkeys((kind, wide)):
        if (
            row := next(
                (row for row in OPERATIONS if row.category == category and row.returns == returns and (returns == kind or row.kind is bpy.types.ShaderNodeVectorMath) and _answers(row, terms, widths)),
                None,
            )
        ) is not None:
            shape = {"float": bpy.types.NodeSocketFloat, "vector3": bpy.types.NodeSocketVector, "color3": bpy.types.NodeSocketColor}[returns]
            operands = tuple(terms[name][:3] if isinstance(terms[name], tuple) and returns == "vector3" else terms[name] for name in row.ports if name in terms)
            return carried(PortValue(Expr.of(row.kind, *operands, *row.constants, members=row.members, socket=row.socket or 0, socket_type=shape)))
    if size > 1:
        rows = ({name: PortValue(value.channel(index) if widths[name] > 1 else value.term) for name, value in inputs.items()} for index in range(size))
        return carried(packed(tuple(calculated(category, output, "float", row, dict.fromkeys(row, 1)).channel(0) for row in rows), color=color))
    match category, tuple(terms.values()):
        case "invert", (value, amount):
            return carried(PortValue(arithmetic("SUBTRACT", amount, value)))
        case (("ifequal" | "ifgreater" | "ifgreatereq"), (left, right, held, other)):
            condition = (
                math("COMPARE", left, right, 0.0) if category == "ifequal" else math("GREATER_THAN", left, right) if category == "ifgreater" else math("SUBTRACT", 1.0, math("LESS_THAN", left, right))
            )
            return carried(PortValue(mix(condition, other, held, socket_type=bpy.types.NodeSocketFloat, clamp_factor=False, clamp_result=False)))
        case _:
            raise MaterialXError(category, kind, "Blender has no node like it")


def _answers(row: Operation, terms: Mapping[str, Input], widths: Mapping[str, int], /) -> bool:
    """Whether a row reads these inputs, Vector Math taking two or three channels alike."""
    loose = row.kind is bpy.types.ShaderNodeVectorMath
    reads = row.read(tuple(terms.get(name) for name in row.ports))
    fits = all(name in widths and (widths[name] == component_count(kind) or (loose and kind == "vector3" and widths[name] == 2)) for name, _, kind in reads)
    return fits and all(terms.get(name) == value for name, value in row.fixed.items())


# --- [COMPOSITION] ----------------------------------------------------------------------

_CARRIED: Final[Mapping[str, tuple[str, ...]]] = MappingProxyType({
    "mix": ("fg", "bg"),
    "rotate2d": ("in",),
    "rotate3d": ("in",),
    **dict.fromkeys(("ifequal", "ifgreater", "ifgreatereq"), ("in1", "in2")),
})
"""Inputs whose UV charts a result still follows."""

READERS: Final[Mapping[str, Callable[[Scene, Node, str, Inputs], PortValue | None]]] = MappingProxyType({
    "fractal2d": noise,
    "fractal3d": noise,
    "geompropvalue": attribute,
    "heighttonormal": height_field,
    "image": sampled_image,
    "noise2d": noise,
    "noise3d": noise,
    "normalmap": normal_vector,
    "place2d": placed_2d,
    "position": position,
    "roughness_anisotropy": widths,
    "tiledimage": tiled_image,
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
