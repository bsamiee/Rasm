"""Write Blender shader values as MaterialX nodes, and read them back as Blender expressions."""

from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass, field
from functools import cache, cached_property, partial, reduce
from math import cos, pi, radians, sin
from types import MappingProxyType
from typing import Final

import bpy
from expression import option
from MaterialX import PyMaterialXCore
from MaterialX.PyMaterialXCore import (
    BSDF_TYPE_STRING,
    createValidName,
    DISPLACEMENT_SHADER_TYPE_STRING,
    Document,
    EDF_TYPE_STRING,
    Node,
    NodeDef,
    NodeGraph,
    Output,
    PortElement,
    SURFACE_SHADER_TYPE_STRING,
    ValueElement,
    VDF_TYPE_STRING,
    VOLUME_SHADER_TYPE_STRING,
)
from msgspec import Struct
from msgspec.structs import replace
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.values import Value
from rasm.image_data.color import working_space
from rasm.image_data.images import image_colorspace
from rasm.image_data.settings import ImageSettings
from rasm.materials.interchange.nodes import COMPOSITES, fractal, Operation, OPERATIONS, SETTLED
from rasm.materials.interchange.trees import (
    carried,
    CARRIERS,
    changes,
    float_values,
    Link,
    LiveTree,
    OUTPUT_VALUE,
    Record,
    recorded,
    remember,
    remembered,
    restored,
    SOCKET_KINDS,
    SOCKET_TYPES,
    Term,
    typed_value,
)
from rasm.materials.surfaces.closures import stock_default
from rasm.materials.surfaces.fields import REFERENCE_WHITE
from rasm.materials.surfaces.inputs import arithmetic, lanes, product, value_or
from rasm.materials.surfaces.normals import bump, geometry_normal, shading_vector, tangent_normal, uv_frame
from rasm.materials.texture_maps.sampling import ADDRESS_MODES, IMAGE_INTERPOLATION, image_texture, MATERIALX_ADDRESS
from rasm.nodes.expressions.simplification import simplified, substituted
from rasm.nodes.expressions.values import broadcast, combine_color, combine_xyz, Component, Expr, Input, math, mix, socket_type_of, vector_math, vector_rotate
from rasm.nodes.geometry.fields import shader_attribute
from rasm.nodes.settings.images import FileImage
from rasm.rasters.color.processors import named_space, REC709_SCENE, space_processor
from rasm.records.faults import Fault
from rasm.records.hashes import content_hash
from rasm.records.iterables import reachable
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materialx.documents import length_units, resolved_filename, search_path
from rasm.textures.materialx.networks import component_count, Feed, graph_value, graph_values, Network, Operand, selected_output, Stated

# --- [VALUES] ---------------------------------------------------------------------------

SLOPE_GAIN: Final = 16.0
"""Height per texture repeat that `heighttonormal` divides out."""
CLOSURES: Final = frozenset((BSDF_TYPE_STRING, EDF_TYPE_STRING, VDF_TYPE_STRING, SURFACE_SHADER_TYPE_STRING, VOLUME_SHADER_TYPE_STRING, DISPLACEMENT_SHADER_TYPE_STRING))
"""MaterialX types that hold shading in place of a value."""
_CHANNELS: Final[tuple[Component, ...]] = ("Red", "Green", "Blue")
SPACES: Final[Mapping[str, str]] = MappingProxyType({
    "srgb_rec709_scene": "srgb_texture",
    REC709_SCENE: "lin_rec709",
    "lin_ap1_scene": "acescg",
    "g22_rec709_scene": "g22_rec709",
    "g18_rec709_scene": "g18_rec709",
    "srgb_p3d65_scene": "srgb_displayp3",
    "lin_p3d65_scene": "lin_displayp3",
})
"""What MaterialX calls the color spaces it converts itself, by interchange identifier. Any other goes by that identifier."""
_IDENTIFIERS: Final[Mapping[str, str]] = MappingProxyType({
    **{held: name for name, held in SPACES.items()},
    **dict.fromkeys(("none", "auto"), ""),
    **dict.fromkeys(("raw", "data"), PyOpenColorIO.ROLE_DATA),
})
_HOLDING: Final = (bpy.types.ShaderNodeTexImage, bpy.types.ShaderNodeTexEnvironment, bpy.types.ShaderNodeTexIES, bpy.types.ShaderNodeScript)
"""Nodes that show a file or a data-block, which their settings alone do not bring back."""
_FLAT: Final = (bpy.types.ShaderNodeUVMap, bpy.types.ShaderNodeAttribute, bpy.types.ShaderNodeMapping)
"""Nodes behind coordinates of two lanes, whose third is 0 already."""
_GENERATED: Final = Expr.of(bpy.types.ShaderNodeTexCoord, socket="Generated", socket_type=bpy.types.NodeSocketVector)

# --- [TYPES] ----------------------------------------------------------------------------


class Receiver(Struct, frozen=True, kw_only=True):
    """What wears a material, as far as one is written or read by it.

    Attributes:
        charts: Mesh property that holds each UV map, by the map's name.
        primary: Property of the UV map drawn by default, empty for the first one a renderer finds.
        densities: Repeats of each UV property along one Blender unit of the surface, by property name.
        bounds: Corner and size of the box that generated coordinates span.
        world_scale: Size in the world against its own coordinates, `None` where several differ.
        tangents: Names the mesh properties holding a chart's tangent and bitangent.
    """

    charts: Mapping[str, str] = MappingProxyType({})
    primary: str = ""
    densities: Mapping[str, float] = MappingProxyType({})
    bounds: tuple[tuple[float, ...], tuple[float, ...]] | None = None
    world_scale: float | None = 1.0
    tangents: Callable[[str], tuple[str, str] | None] = lambda _: None

    @property
    def density(self) -> float:
        """Repeats of the drawn UV map along one Blender unit, 1 where nothing says."""
        return self.densities.get(self.primary, 1.0)


@dataclass(frozen=True, slots=True, kw_only=True, eq=False)
class Exchange:
    """A Blender scene, what wears the material in it, and what the material lost on its way.

    Attributes:
        meters_per_unit: Length of one Blender unit.
        scene_meters: Meters in one unit of the scene on the other side, `None` where a document states its own units.
        white_luminance: Light in cd/m² that Blender renders as 1.
        receiver: What wears the material.
        losses: Filled with what the other side could not hold.
    """

    meters_per_unit: float
    scene_meters: float | None = None
    white_luminance: float = REFERENCE_WHITE
    receiver: Receiver = field(default_factory=Receiver)
    losses: list[Fault] = field(default_factory=list)

    @property
    def units(self) -> tuple[float, float]:
        """What a record of a Blender node holds good for."""
        return self.meters_per_unit, self.white_luminance

    def told(self, place: str, member: str, cause: str | None, reason: TextureReason = TextureReason.APPROXIMATED, /) -> None:
        """Reports what the other side cannot hold of a node."""
        self.losses.extend(Fault.of(reason, place, cause, member=member))


@dataclass(frozen=True, slots=True, kw_only=True, eq=False)
class Frame(Exchange):
    """Scene and object a written material is read on.

    Attributes:
        image: Places an image beside the material and answers its reference.
        baked: Samples a live output over the drawn UV map and answers the image, absent where nothing can be baked.
    """

    image: Callable[[bpy.types.Image], str | None] = lambda _: None
    baked: Callable[[bpy.types.NodeSocket, str], str | None] = lambda _source, _kind: None


class InexpressibleError(MaterialXError):
    """Value no MaterialX node states, naming the node and why."""


# --- [OPERATIONS] -----------------------------------------------------------------------


def texture_box(mesh: bpy.types.Mesh, /) -> tuple[tuple[float, ...], tuple[float, ...]]:
    """Corner and size of the box that generated coordinates span on a mesh."""
    size, center = (numpy.asarray(lanes, dtype=numpy.float64) for lanes in (mesh.texspace_size, mesh.texspace_location))
    return float_values(center - size), float_values(2.0 * size)


# --- [WRITING]


def value_writer(document: Document, live: LiveTree, frame: Frame, /) -> tuple[Callable[[Input, str], Feed | None], Callable[[Node, Expr], Node]]:
    """Returns a function that writes a term once and answers it as a MaterialX type, or nothing for an input left to its default, and one that keeps a Blender node on what stands for it.

    A value MaterialX cannot state is baked over the object where the frame can, else its input keeps the value typed on the socket. Either is reported.
    """
    defined: dict[str, NodeDef] = {}
    written: dict[tuple[Expr, str], Term] = {}
    worn = frame.receiver

    def refused(expr: Expr, cause: str, /) -> InexpressibleError:
        return InexpressibleError(live.place(expr), cause)

    def named(expr: Expr, /) -> Term:
        return written.get((expr.occurrence, str(expr.socket)))

    def kept(made: Node, expr: Expr, /) -> Node:
        """Records a node on what stands for it, which those reading it link to."""
        remember(made, recorded(expr, named), frame.units)
        written[expr.occurrence, str(expr.socket)] = Link(made.getName())
        return made

    def chart_property(expr: Expr, /) -> str:
        """Names the mesh property behind the UV map a node states, that of the drawn one where it states none."""
        name = str(expr.members.get("uv_map") or "")
        return worn.charts.get(name, name) or worn.primary

    def scoped(network: Network, parameters: Mapping[str, PyMaterialXCore.Input] | None = None, /) -> Callable[[Input, str], Feed | None]:
        """Writes into the document, or into the graph of a definition that reads its inputs."""
        node = network.node

        def value(term: Input, kind: str, /) -> Feed | None:
            if not isinstance(term, Expr):
                return None if term is None else constant_operand(term, kind)
            address = term.occurrence, str(term.socket)
            try:
                held = placed(*address, term.socket_type)
            except InexpressibleError as cause:
                if parameters is not None or term not in live.taps:
                    raise
                held = replaced(term, kind, str(cause.args[-1]))
            else:
                if parameters is None and isinstance(held, Node):
                    written[address] = Link(held.getName())
            return None if held is None else converted(network, held, kind)

        @cache
        def replaced(term: Expr, kind: str, cause: str, /) -> Feed | None:
            """Stands an image or the socket's own value in for a term, which a record keeps as the node it was unless that shows a file."""
            tap, place = live.taps[term], live.place(term)
            if (file := frame.baked(tap.source, kind)) is None:
                stand = None if tap.target.hide_value else typed_value(tap.target)
                held = None if stand is None else constant_operand(stand, kind)
                frame.told(place, f"its link to {tap.target.name}", cause, TextureReason.OMITTED)
            else:
                source = Stated(file, space="lin_rec709" if kind == "color3" else "")
                held = node("image", kind if kind in {"float", "color3"} else "vector3", place, file=source, texcoord=chart(""), uaddressmode="clamp", vaddressmode="clamp")
                stand = Link(held.getName())
                frame.told(place, tap.source.name, cause, TextureReason.BAKED)
            if term.kind in _HOLDING:
                written[term.occurrence, str(term.socket)] = stand
            return held

        @cache
        def placed(source: Expr, socket: str, shape: type[bpy.types.NodeSocket], /) -> Feed | None:
            expr = source.at(int(socket) if socket.isdigit() else socket, shape)
            label, settings = live.label(expr), expr.members
            terms = {str(address): term for address, term in expr.inputs}
            row = tuple(terms.values())

            match expr.kind:
                case bpy.types.NodeGroupInput if parameters is not None:
                    return parameters[socket]
                case bpy.types.ShaderNodeValue | bpy.types.ShaderNodeRGB:
                    kind = SOCKET_KINDS[expr.socket_type]
                    return node("constant", kind, label, value=constant_operand(settings[OUTPUT_VALUE], kind))
                case bpy.types.ShaderNodeSeparateColor if settings["mode"] == "HSV":
                    return node("extract", "float", label, **{"in": node("rgbtohsv", "color3", label, **{"in": value(row[0], "color3")})}, index=_CHANNELS.index(str(expr.socket)))
                case bpy.types.ShaderNodeCombineColor if settings["mode"] == "HSV":
                    given = {f"in{index}": value(term, "float") for index, term in enumerate(row[:3], 1)}
                    return node("hsvtorgb", "color3", label, **{"in": node("combine3", "color3", label, **given)})
                case bpy.types.ShaderNodeRGBToBW:
                    return value(row[0], "float")
                case bpy.types.ShaderNodeNewGeometry if socket == "Incoming":
                    return node("multiply", "vector3", label, in1=node("viewdirection", "vector3", label, space="world"), in2=-1.0)
                case bpy.types.ShaderNodeTexImage:
                    return image(expr, terms.get("Vector"), label)
                case bpy.types.ShaderNodeUVMap:
                    return chart(chart_property(expr))
                case bpy.types.ShaderNodeTexCoord if socket == "UV":
                    return chart(worn.primary)
                case bpy.types.ShaderNodeTexCoord if socket == "Generated":
                    if worn.bounds is None:
                        raise refused(expr, "Generated coordinates need the object the material is on")
                    position = Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector)
                    return value(vector_math("DIVIDE", vector_math("SUBTRACT", position, worn.bounds[0]), worn.bounds[1]), "vector3")
                case bpy.types.ShaderNodeAttribute | bpy.types.ShaderNodeVertexColor if settings.get("attribute_type", "GEOMETRY") == "GEOMETRY" and (
                    name := str(settings.get("attribute_name") or settings.get("layer_name") or "")
                ):
                    held = node("geompropvalue", {"Alpha": "color4", "Fac": "float", "Factor": "float", "Vector": "vector3"}.get(socket, "color3"), label, geomprop=name)
                    return node("extract", "float", label, **{"in": held}, index=3) if socket == "Alpha" else held
                case bpy.types.ShaderNodeTangent if settings["direction_type"] == "UV_MAP":
                    if (held := chart_property(expr)) == worn.primary:
                        return node("tangent", "vector3", label, space="world")
                    if (names := worn.tangents(held)) is None:
                        raise refused(expr, f"The receiving mesh holds no tangents of {held}")
                    return node("normalize", "vector3", label, **{"in": direction(names[0])})
                case bpy.types.ShaderNodeVectorRotate if settings["rotation_type"] != "EULER_XYZ" and settings["invert"] is False and terms.get("Center") in {None, (0.0, 0.0, 0.0)}:
                    mode = str(settings["rotation_type"])
                    axis = value(terms["Axis"], "vector3") if mode == "AXIS_ANGLE" else tuple(float(mode[0] == name) for name in "XYZ")
                    return node("rotate3d", "vector3", label, **{"in": value(terms["Vector"], "vector3")}, amount=value(product(terms["Angle"], -180.0 / pi), "float"), axis=axis)
                case bpy.types.ShaderNodeTexNoise if (octaves := _octaves(expr)) is not None:
                    point, scale, _, roughness, lacunarity, _ = row
                    category, where, shaped = ("fractal2d", "texcoord", "vector2") if settings["noise_dimensions"] == "2D" else ("fractal3d", "position", "vector3")
                    at = value(vector_math("SCALE", _GENERATED if point is None else point, scale), shaped)
                    return node(category, "float", label, octaves=octaves, lacunarity=value(lacunarity, "float"), diminish=value(roughness, "float"), **{where: at})
                case bpy.types.ShaderNodeNormalMap if settings["space"] == "TANGENT" and settings["convention"] == "OPENGL" and row[0] == 1.0:
                    made = node("normalmap", "vector3", label, **{"in": value(row[1], "vector3")}, **normal_frame(expr, label))
                    return kept(made, expr) if parameters is None else made
                case bpy.types.ShaderNodeBump:
                    made = sloped(terms, label, -1.0 if settings["invert"] is True else 1.0)
                    return kept(made, expr) if parameters is None else made
                case _:
                    pass
            if (operation := next((held for held in OPERATIONS if held.matches(expr)), None)) is None:
                return defined_node(expr, terms, label)
            made = node(operation.category, operation.returns, label, **operation.fixed, **{name: value(term, kind) for name, term, kind in operation.read(row)})
            gain = 1.0 if frame.scene_meters is None or (operation.category, operation.fixed.get("space")) != ("position", "world") else frame.scene_meters / frame.meters_per_unit
            return made if gain == 1.0 else node("multiply", "vector3", "position_in_units", in1=made, in2=gain)

        # --- [IMAGES]

        def image(expr: Expr, at: Input, label: str, /) -> Feed | None:
            held = live.behind(expr).node
            picture = held.image if isinstance(held, bpy.types.ShaderNodeTexImage) else None
            if picture is None:
                return (0.0, 0.0, 0.0) if expr.socket == "Color" else 1.0
            if expr.members["projection"] != "FLAT" or picture.source in {"SEQUENCE", "MOVIE", "VIEWER"} or (file := frame.image(picture)) is None:
                raise refused(expr, f"MaterialX reads no {str(expr.members['projection']).lower()} projection of a {picture.source.lower()} image")
            space = graph_value(picture.name, image_colorspace(picture, PyOpenColorIO.GetCurrentConfig()))
            address, blend = MATERIALX_ADDRESS[str(expr.members["extension"])], str(expr.members["interpolation"]).lower()
            sampled = pixels(file, "" if space.isData() else space.getInteropID() or space.getName(), address, "cubic" if blend == "smart" else blend, at, label)
            if expr.socket == "Alpha":
                return node("extract", "float", f"{label} alpha", **{"in": sampled}, index=3)
            if picture.depth != (32 if picture.is_float else 8):
                return sampled
            gray = node("convert", "color3", label, **{"in": node("extract", "float", label, **{"in": sampled}, index=0)})
            remember(gray, Link(sampled.getName()), frame.units)
            return gray

        @cache
        def pixels(file: str, space: str, address: str, interpolation: str, at: Input, label: str, /) -> Node:
            where = drawn() if at is None else value(at, "vector2")
            source = Stated(file, space=SPACES.get(space, space))
            return node("image", "color4" if space else "vector4", label, file=source, texcoord=where, uaddressmode=address, vaddressmode=address, filtertype=interpolation)

        # --- [CHARTS]

        @cache
        def chart(name: str, /) -> Node:
            return node("geompropvalue", "vector2", name, geomprop=name) if name else node("texcoord", "vector2")

        def drawn() -> Node | None:
            """Reads the UV map drawn by default, which an input finds on its own where no name is known."""
            return chart(worn.primary) if worn.primary else None

        def direction(name: str, /) -> Node:
            return node("transformvector", "vector3", name, **{"in": node("geompropvalue", "vector3", name, geomprop=name)}, fromspace="object", tospace="world")

        def normal_frame(expr: Expr, label: str, /) -> dict[str, Operand]:
            """Connects the tangents of a UV map that is not drawn by default."""
            if (held := chart_property(expr)) == worn.primary:
                return {}
            if (names := worn.tangents(held)) is None:
                frame.told(label, f"the tangents of {held}", "It turns with the default UV map instead")
                return {}
            along, across = map(direction, names)
            unit = node("normalize", "vector3", label, **{"in": along})
            cross = node("crossproduct", "vector3", label, in1=node("normal", "vector3", space="world"), in2=unit)
            hand = node("sign", "float", label, **{"in": node("dotproduct", "float", label, in1=cross, in2=across)})
            return {"tangent": unit, "bitangent": node("multiply", "vector3", label, in1=cross, in2=hand)}

        def sloped(terms: Mapping[str, Input], label: str, side: float, /) -> Node:
            """Turns a height in Blender units into the slope of one texture repeat."""
            if worn.primary not in worn.densities:
                frame.told(label, "the depth of the relief", "Its slope is right where the texture repeats once a unit")
            strength = value(product(terms["Strength"], SLOPE_GAIN * worn.density), "float")
            height = node("heighttonormal", "vector3", label, **{"in": value(terms["Height"], "float")}, scale=strength, texcoord=drawn())
            return node("normalmap", "vector3", label, **{"in": height}, scale=value(product(terms["Distance"], side), "float"), normal=value(terms.get("Normal"), "vector3"))

        # --- [DEFINITIONS]

        def defined_node(expr: Expr, terms: Mapping[str, Input], label: str, /) -> Node:
            """Places a definition of this document for a node MaterialX states as several, which reads back as the node it was."""
            composite, title = COMPOSITES.get(expr.kind), rna_definition(expr.kind).name
            if composite is None:
                raise refused(expr, f"MaterialX has no node like {title}")
            given = {name: _GENERATED if term is None and name == "Vector" and "Tex" in expr.kind.__name__ else term for name, term in terms.items()}
            settled = {name: term for name, term in given.items() if name in SETTLED and isinstance(term, int | float)}
            linked = {name: term for name, term in given.items() if name not in settled and term is not None}
            shapes = {name: socket_type_of(term) for name, term in linked.items()} | {name: shape for name, shape in live.behind(expr).sockets.items() if name in linked}
            body = composite(settled | {name: Expr(kind=bpy.types.NodeGroupInput, socket=name, socket_type=shapes[name]) for name in linked}, expr)
            if body is None:
                raise refused(expr, f"MaterialX states no {title} with these settings")
            ports = {createValidName(name.lower()): name for name in linked}
            record = recorded(replace(expr, members={member: value for member, value in expr.members.items() if member != "label"}), named, settled, ports)
            identity = content_hash(NodeDef, record, sorted((name, SOCKET_KINDS[shape]) for name, shape in shapes.items())).hex()[:8]
            name = f"{title.lower().replace(' ', '_').replace('/', '_')}_{identity}"
            if name not in defined:
                defined[name] = definition(name, title, record, {held: SOCKET_KINDS[shapes[held]] for held in linked}, body)
            made = network.placed(name, label, name, record.shape)
            for port in defined[name].getActiveInputs():
                if (stated := value(linked[ports[port.getName()]], port.getType())) is not None:
                    network.connect(made, port, stated)
            return made

        return value

    def definition(name: str, title: str, record: Record, kinds: Mapping[str, str], body: Input, /) -> NodeDef:
        made = document.addNodeDef(f"ND_{name}", record.shape, name)
        made.setAttribute("uiname", title)
        entries = {held: made.addInput(port, kinds[held]) for port, held in record.ports.items()}
        for held, entry in entries.items():
            entry.setValueString(", ".join(("0.0",) * component_count(kinds[held])))
            entry.setAttribute("uiname", held)
        graph = document.addNodeGraph(f"NG_{name}")
        graph.setNodeDefString(made.getName())
        inside = Network(graph)
        output = scoped(inside, entries)(body, record.shape)
        graph.addOutput("out", record.shape).setConnectedNode(output if isinstance(output, Node) else inside.node("dot", record.shape, **{"in": output}))
        remember(made, record)
        return made

    return scoped(Network(document, live.labels)), kept


def converted(network: Network, operand: Feed, kind: str, /) -> Feed:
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


def constant_operand(value: Value, kind: str, /) -> Feed:
    """Restates a socket's own value as a MaterialX type, colors in linear Rec.709."""
    lanes = float_values(value)
    match kind:
        case "boolean":
            return any(lanes)
        case "float" | "integer":
            number = sum(lane * share for lane, share in zip(lanes, luma(), strict=False)) if len(lanes) == 4 else sum(lanes) / len(lanes)
            return int(number) if kind == "integer" else number
        case _:
            held = (*(lanes * component_count(kind) if len(lanes) == 1 else lanes), 0.0, 1.0)[: component_count(kind)]
            return (*rec709(held[:3]), *held[3:]) if kind.startswith("color") else held


@cache
def rec709(color: tuple[float, ...], /) -> tuple[float, ...]:
    """Converts a color from Blender's working space."""
    return tuple(graph_value(color, space_processor(PyOpenColorIO.GetCurrentConfig(), working_space(), REC709_SCENE)).applyRGB(list(color)))


@cache
def luma() -> tuple[float, float, float]:
    """Weighs channels as Blender reads a color as a number."""
    red, green, blue = PyOpenColorIO.GetCurrentConfig().getDefaultLumaCoefs()
    return red, green, blue


def interchange_space(space: str, /) -> str:
    """Names a color space of a document by its interchange identifier, numbers as data and nothing for one it leaves open."""
    return _IDENTIFIERS.get(space, space)


def _octaves(expr: Expr, /) -> int | None:
    """Counts the octaves of noise that is their plain sum, the one MaterialX has a node for."""
    settings = expr.members
    plain = settings["noise_type"] == "FBM" and settings["noise_dimensions"] in {"2D", "3D"} and settings["normalize"] is False
    match tuple(term for _, term in expr.inputs)[-4:]:
        case (float(detail), _, _, 0.0) if plain and detail.is_integer():
            return int(detail) + 1
        case _:
            return None


# --- [READING]


class PortValue(Struct, frozen=True):
    """A value read from a document.

    Attributes:
        value: Expression or literal.
        components: Scalar components where the expression alone loses one.
        encoding: Color space of a file name.
        unit: MaterialX unit of distance.
        strength: Set for a height that waits for the normal map turning it into a bump.
        labeled: Node that holds a number, vector or color under the label somebody gave it.
    """

    value: Input
    components: tuple[Input[float], ...] = ()
    encoding: str = ""
    unit: str = ""
    strength: Input = None
    labeled: Expr | None = None

    @property
    def term(self) -> Input:
        """Expression or literal, refusing a height outside a normal map."""
        if self.strength is not None:
            raise MaterialXError("heighttonormal", "Blender turns a height into a normal only at its normalmap")
        return self.value

    @property
    def control(self) -> Input:
        """The term for whatever takes it as it is, a labeled number as the node that holds it."""
        return value_or(self.labeled, self.term)

    @property
    def numbers(self) -> NDArray[numpy.float64] | None:
        """Lanes of a number, vector or color that nothing is linked to."""
        return numpy.array(float_values(self.value)) if isinstance(self.value, int | float | tuple) else None

    def channel(self, index: int, /) -> Input[float]:
        """Reads one scalar component."""
        match self.term, self.numbers:
            case _ if index < len(self.components):
                return self.components[index]
            case Expr(socket_type=bpy.types.NodeSocketColor | bpy.types.NodeSocketVector) as term, _ if index < 3:
                return lanes(term)[index]
            case Expr() as term, _ if index == 0:
                return term
            case _, numpy.ndarray() as numbers if index < numbers.size:
                return float(numbers[index])
            case _:
                raise MaterialXError("missing MaterialX component", index)


@dataclass(frozen=True, slots=True, kw_only=True, eq=False)
class Scene(Exchange):
    """Blender scene and mesh a document is read into.

    Attributes:
        lengths: Meters in a length of OpenPBR without a unit, `None` where its own unit holds.
        load: Declares the image at a path with its color space, one that may be missing where nothing is there.
    """

    lengths: float | None = None
    load: Callable[[str, ImageSettings], FileImage]

    def distance(self, value: PortValue, target: float, default: str = "", /) -> Input:
        """Restates an authored length, `target` being the meters in one unit of the result."""
        units = length_units()
        plain = target if self.scene_meters is None else self.scene_meters
        meters = units[value.unit] if value.unit else plain if not default else self.lengths if self.lengths is not None and default == "centimeter" else units[default]
        return value.term if meters == target else product(value.term, meters / target)


class ReadNode(Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A node of a document with its inputs read.

    Attributes:
        scene: Blender scene it is read into.
        place: Path of the node in its document.
        category: MaterialX node category.
        kind: MaterialX type of the output being read.
        inputs: Value of each input.
        kinds: MaterialX type of each input.
        origin: Shader it was written from, as it was then, absent where that no longer stands without what is gone.
        changed: Inputs that state something else since, as `changes` names them.
    """

    scene: Scene
    place: str
    category: str
    kind: str
    inputs: Mapping[str, PortValue]
    kinds: Mapping[str, str]
    origin: Expr | None = None
    changed: frozenset[str] = frozenset()

    @cached_property
    def terms(self) -> Mapping[str, Input]:
        """Expression or literal of each input."""
        return {name: held.term for name, held in self.inputs.items()}

    @cached_property
    def controls(self) -> Mapping[str, Input]:
        """The terms for whatever takes them as they are, a labeled number as the node that holds it."""
        return {name: held.control for name, held in self.inputs.items()}

    @property
    def is_colored(self) -> bool:
        """Whether the output is a color."""
        return self.kind.startswith("color")

    def width(self, name: str, /) -> int:
        """Counts the lanes of an input, none for one the node lacks."""
        return component_count(self.kinds.get(name, ""))

    def named(self, /, **ports: str) -> dict[str, Input]:
        """Reads the terms a model states as they are, by the names it gives them."""
        return {term: self.controls[port] for term, port in ports.items()}

    def told(self, member: str, cause: str, reason: TextureReason = TextureReason.APPROXIMATED, /) -> None:
        """Reports what Blender cannot hold of it."""
        self.scene.told(self.place, member, cause, reason)


def value_reader(document: Document, scene: Scene, closure: Callable[[ReadNode], Input], /) -> Callable[[PortElement], PortValue]:
    """Returns a reader of the values in a document, a node kept from Blender as it was and any other that shades by `closure`."""
    search = search_path()
    config = PyOpenColorIO.GetCurrentConfig()
    known = set[Expr]()

    def literal(port: PortElement, /) -> PortValue:
        kind, value = port.getType(), port.getValue()
        match value:
            case None if isinstance(port, PyMaterialXCore.Input) and port.getDefaultGeomPropString() == "UV0":
                return PortValue(uv_frame("")[0])
            case None | "" if kind in CLOSURES:
                return PortValue(None)
            case None | bool() | int() | float():
                return PortValue(value, unit=port.getUnit() or port.getActiveUnit())
            case str():
                return PortValue(resolved_filename(port, search) if kind == "filename" else value, encoding=port.getActiveColorSpace())
            case PyMaterialXCore.Matrix33() | PyMaterialXCore.Matrix44():
                if value != value.IDENTITY:
                    scene.told(
                        option.of_optional(port.getParent()).default_value(port).getNamePath(),
                        "its matrix",
                        "Blender's shaders hold none, so what passes through it stays as it is",
                        TextureReason.OMITTED,
                    )
                return PortValue(None)
            case _ if component_count(kind) == 0:
                raise MaterialXError(port.getNamePath(), "Blender's shaders hold no value like it", kind)
            case _:
                channels = float_values(value)
                space = interchange_space(port.getActiveColorSpace()) if kind.startswith("color") else ""
                if space not in {"", PyOpenColorIO.ROLE_DATA}:
                    channels = (*graph_value(space, space_processor(config, space, working_space())).applyRGB(list(channels[:3])), *channels[3:])
                return PortValue((*channels, 0.0) if len(channels) == 2 else (*channels, 1.0) if kind == "color3" else channels, unit=port.getUnit() or port.getActiveUnit())

    def translated(node: Node, declaration: NodeDef, output: Output, operand: Callable[[str], PortValue], /) -> PortValue:
        ports, place = {port.getName(): port for port in declaration.getActiveInputs()}, node.getNamePath()

        @cache
        def read(name: str, /) -> PortValue:
            """Reads an input, or its default where Blender holds nothing like the value behind it."""
            try:
                return operand(name)
            except MaterialXError as cause:
                scene.told(place, f"what feeds {name}", str(cause), TextureReason.OMITTED)
                return literal(ports[name])

        if isinstance(record := remembered(declaration), Record) and not changes(declaration, record):
            return PortValue(restored(record, linked, {record.ports[name]: read(name).control for name in ports if node.getInput(name) is not None}))
        origin = remembered(node)
        changed = frozenset[str]() if origin is None else changes(node, origin, scene.units)
        if origin is not None and not changed:
            return PortValue(linked(origin.name) if isinstance(origin, Link) else restored(origin, linked))
        implementation = declaration.getImplementation()
        if isinstance(implementation, NodeGraph) and declaration.getDocument().getDataLibrary() is not None:
            return expanded(implementation, output, read)
        found = ReadNode(
            scene=scene,
            place=place,
            category=declaration.getNodeString(),
            kind=output.getType(),
            inputs={name: read(name) for name in ports},
            kinds={name: port.getType() for name, port in ports.items()},
            origin=returning(origin) if isinstance(origin, Record) and output.getType() == SURFACE_SHADER_TYPE_STRING else None,
            changed=changed,
        )
        if found.kind in CLOSURES:
            return PortValue(closure(found))
        reader = READERS.get(found.category)
        try:
            special = None if reader is None else reader(found)
            value = calculated(found) if special is None else special
        except MaterialXError:
            if not isinstance(implementation, NodeGraph):
                raise
            return expanded(implementation, output, read)
        return replace(value, value=simplified(value.value)) if isinstance(node.getParent(), NodeGraph) and isinstance(value.value, Expr) else value

    def shown(node: Node, declaration: NodeDef, output: Output, operand: Callable[[str], PortValue], /) -> PortValue:
        """Reads a node of the document under its label, unless it only hands on what another one shows."""
        held, label = translated(node, declaration, output, operand), node.getAttribute(ValueElement.UI_NAME_ATTRIBUTE)
        if label and held.labeled is None and (not isinstance(held.value, Expr) or held.value.occurrence not in known):
            held = labeled(held, label, output.getType())
        if isinstance(held.value, Expr):
            known.add(held.value.occurrence)
        return held

    def expanded(graph: NodeGraph, output: Output, interface: Callable[[str], PortValue], /) -> PortValue:
        return reader(graph, interface)(selected_output(graph, output.getName()))

    def reader(scope: Document | NodeGraph, interface: Callable[[str], PortValue] | None = None, /) -> Callable[[PortElement | Node], PortValue]:
        operation = shown if interface is None else translated
        return graph_values(scope, operation, literal, interface=interface, connection=lambda port, value: replace(value, unit=port.getUnit()) if port.getUnit() else value)

    def linked(name: str, /) -> Input:
        if (node := document.getNode(name)) is None:
            raise MaterialXError(name, "missing MaterialX node")
        return whole(node).control

    def returning(record: Record, /) -> Expr | None:
        """Places the shader a node was written from, with the usual value of its socket where the node that fed it is gone."""
        kind = getattr(bpy.types, record.node)
        gone = {name: stock_default(kind, name) for name, term in record.inputs.items() if isinstance(term, Link) and document.getNode(term.name) is None}
        shaders = {name: returning(term) for name, term in record.inputs.items() if isinstance(term, Record) and term.shape == SURFACE_SHADER_TYPE_STRING}
        try:
            return None if None in shaders.values() else restored(record, linked, gone | shaders)
        except MaterialXError:
            return None

    whole = reader(document)
    return whole


def labeled(held: PortValue, label: str, kind: str, /) -> PortValue:
    """Labels the Blender node that shows a value, and gives a number, vector or color one of its own to carry the label."""
    match held.value:
        case Expr() as shown:
            main = shown.occurrence
            named = replace(main, members={**main.members, "label": label})
            value = named.at(shown.socket, shown.socket_type)

            def over(component: Input, /) -> Input:
                match component:
                    case Expr() if component.occurrence is main:
                        return named.at(component.socket, component.socket_type)
                    case Expr():
                        return substituted(component, shown, value, label)
                    case number:
                        return number

            return replace(held, value=value, components=tuple(map(over, held.components)))
        case int() | float() | tuple() as value if (shape := SOCKET_TYPES.get(kind)) is not None and shape in CARRIERS:
            return replace(held, labeled=carried(value, shape, label))
        case _:
            return held


# --- [TEXTURES]


def sampled_image(node: ReadNode, /) -> PortValue:
    """Samples one image file through its own UV coordinates and color space."""
    file, coordinates, border = (node.inputs[key] for key in ("file", "texcoord", "default"))
    across, down = (str(node.terms.get(key, "periodic")) for key in ("uaddressmode", "vaddressmode"))
    if across != down or any(node.terms.get(key) not in {"", None} for key in ("layer", "framerange")):
        raise MaterialXError(node.place, "Blender repeats an image alike in both directions and reads neither layers nor frames")
    if file.term in {"", None}:
        return border
    space = interchange_space(file.encoding) if node.is_colored else PyOpenColorIO.ROLE_DATA
    known = named_space(PyOpenColorIO.GetCurrentConfig(), space).map(PyOpenColorIO.ColorSpace.getName).to_optional() if space else None
    if space and known is None:
        raise MaterialXError(node.place, "Blender's color configuration has no space", space)
    width = component_count(node.kind)
    if across == "constant" and any(border.channel(index) != 0.0 for index in range(width)):
        node.told("its border", "Blender surrounds a clipped image with black")
    picture = node.scene.load(str(file.term), ImageSettings(colorspace=known, alpha_mode="CHANNEL_PACKED"))
    if picture.settings.missing_ok:
        node.told("its picture", f"{picture.path} is gone. The node keeps the path, which File > External Data > Find Missing Files mends", TextureReason.OMITTED)
    texture = image_texture(
        picture, uv_frame("")[0] if coordinates.term is None else coordinates.term, members={"extension": ADDRESS_MODES[across][0], "interpolation": IMAGE_INTERPOLATION[str(node.terms["filtertype"])]}
    )
    channels = (*(texture[name] for name in _CHANNELS), texture.at("Alpha"))[:width]
    return PortValue(texture, channels) if width > 2 else packed(channels)


def tiled_image(node: ReadNode, /) -> PortValue:
    """Places a repeating image by its tiling and by the size it has against the size of one UV tile."""
    image, tile = (length_units()[node.inputs[key].unit or "meter"] for key in ("realworldimagesize", "realworldtilesize"))
    match tuple(node.inputs[key].numbers for key in ("uvtiling", "uvoffset", "realworldimagesize", "realworldtilesize")):
        case (numpy.ndarray() as tiling, numpy.ndarray() as offset, numpy.ndarray() as size, numpy.ndarray() as spread):
            ratio = tile * spread[:2] / (image * size[:2])
            return sampled_image(replace(node, inputs={**node.inputs, "texcoord": placed_chart(node.inputs["texcoord"], scale=tiling[:2] * ratio, location=-offset[:2] * ratio)}))
        case _:
            raise MaterialXError(node.place, "linked tile sizes")


def placed_chart(coordinates: PortValue, /, *, scale: NDArray[numpy.float64], location: NDArray[numpy.float64], turn: float = 0.0) -> PortValue:
    """Moves UV coordinates with one Mapping node, or leaves them where nothing moves."""
    if numpy.allclose((*scale, *location, turn), (1.0, 1.0, 0.0, 0.0, 0.0), atol=1e-7):
        return coordinates
    at = uv_frame("")[0] if coordinates.term is None else coordinates.term
    placement = ((*location.tolist(), 0.0), (0.0, 0.0, turn), (*scale.tolist(), 1.0))
    return PortValue(Expr.of(bpy.types.ShaderNodeMapping, at, *placement, socket_type=bpy.types.NodeSocketVector, vector_type="POINT"))


def placed_2d(node: ReadNode, /) -> PortValue | None:
    """Reads a placement that scales, turns and then moves as one Mapping node."""
    match tuple(node.inputs[key].numbers for key in ("pivot", "scale", "offset", "rotate", "operationorder")):
        case (numpy.ndarray() as pivot, numpy.ndarray() as scale, numpy.ndarray() as offset, numpy.ndarray() as angle, numpy.ndarray() as order) if not order.any():
            turn, grown = -radians(angle.item()), 1.0 / scale[:2]
            spun = numpy.array(((cos(turn), -sin(turn)), (sin(turn), cos(turn)))) @ (pivot[:2] * grown)
            return placed_chart(node.inputs["texcoord"], scale=grown, location=(pivot - offset)[:2] - spun, turn=turn)
        case _:
            return None


def widths(node: ReadNode, /) -> PortValue:
    """Reads both widths of a highlight, the same expression twice for a round one."""
    roughness, stretch = (node.inputs[name].channel(0) for name in ("roughness", "anisotropy"))
    square = product(roughness, roughness)
    if stretch == 0.0:
        return packed((square, square))
    aspect = arithmetic("SQRT", arithmetic("SUBTRACT", 1.0, stretch))
    return packed((arithmetic("DIVIDE", square, aspect), product(square, aspect)))


def attribute(node: ReadNode, /) -> PortValue | None:
    """Reads a UV map the mesh holds, or any other property as a geometry attribute."""
    name, size = str(node.terms["geomprop"] or ""), component_count(node.kind)
    if not name or not (0 < size < 4 or node.is_colored):
        return None
    if node.kind == "vector2" and name in node.scene.receiver.charts:
        return PortValue(uv_frame(name)[0])
    held = shader_attribute(name, bpy.types.NodeSocketColor if node.is_colored else bpy.types.NodeSocketFloat if size == 1 else bpy.types.NodeSocketVector)
    return PortValue(held, (*map(PortValue(held).channel, range(3)), held.at("Alpha", bpy.types.NodeSocketFloat)) if size == 4 else ())


def noise(node: ReadNode, /) -> PortValue | None:
    """Places Noise Texture for the noises both hosts compute alike, and a noise of the same kind for the rest."""
    flat, amplitude, pivot = "texcoord" in node.inputs, node.inputs["amplitude"], node.inputs.get("pivot", PortValue(0.0))
    point, octaves = node.terms["texcoord" if flat else "position"], node.inputs.get("octaves", PortValue(1)).numbers
    if octaves is None:
        return None
    at = Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector) if point is None else point
    made = fractal(at, max(int(octaves[0]), 1), node.terms.get("diminish", 0.5), node.terms.get("lacunarity", 2.0), dimensions="2D" if flat else "3D")

    def raised(lane: Expr, index: int, /) -> Input[float]:
        return arithmetic("ADD", product(lane, amplitude.channel(index)), pivot.channel(0))

    if (size := component_count(node.kind)) == 1:
        return PortValue(raised(made, 0))
    node.told("the colors of its noise", "Its channels after the first follow another pattern")
    colors = made.at("Color", bpy.types.NodeSocketColor)
    return packed(tuple(raised(colors[channel], index if node.width("amplitude") > 1 else 0) for index, channel in enumerate(_CHANNELS[:size])), color=node.is_colored)


def position(node: ReadNode, /) -> PortValue | None:
    """Reads a position in the world in units of the scene it comes from."""
    scene = node.scene
    if node.terms["space"] != "world" or scene.scene_meters is None or scene.scene_meters == scene.meters_per_unit:
        return None
    held = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    return PortValue(vector_math("SCALE", held, scene.meters_per_unit / scene.scene_meters))


# --- [NORMALS]


def height_field(node: ReadNode, /) -> PortValue | None:
    """Keeps a height sampled over the drawn chart for the normal map that reads it."""
    if _uv_maps((node.terms["texcoord"],)) != {""}:
        return None
    return PortValue(node.terms["in"], strength=product(node.terms["scale"], 1.0 / (SLOPE_GAIN * node.scene.receiver.density)))


def normal_vector(node: ReadNode, /) -> PortValue:
    """Reads a bump, a tangent-space normal on the chart of its image, or a normal in a frame of its own."""
    sample, scale = node.inputs["in"], node.inputs["scale"]
    tangent, bitangent, normal = authored = tuple(node.inputs[axis].term for axis in ("tangent", "bitangent", "normal"))
    if sample.strength is not None:
        return PortValue(bump(sample.value, distance=scale.term, strength=sample.strength, normal=normal))
    charts = _uv_maps(held for held in _behind((sample.term,)) if held.kind is bpy.types.ShaderNodeTexImage)
    chart = next(iter(charts)) if len(charts) == 1 else ""
    along, across = (scale.channel(index if node.width("scale") > 1 else 0) for index in range(2))
    if authored == (None, None, None):
        plain = along == across == 1.0
        encoded = sample.term if plain else vector_math("MULTIPLY_ADD", vector_math("SUBTRACT", sample.term, (0.5, 0.5, 1.0)), combine_xyz(along, across, 1.0), (0.5, 0.5, 1.0))
        return PortValue(tangent_normal(encoded, uv_map=chart))
    signed = PortValue(vector_math("MULTIPLY_ADD", sample.term, 2.0, -1.0))
    axes = value_or(tangent, uv_frame(chart)[1]), value_or(bitangent, bitangent_of(chart)), value_or(normal, geometry_normal())
    turned = (vector_math("SCALE", axis, product(signed.channel(index), gain)) for index, (axis, gain) in enumerate(zip(axes, (along, across, 1.0), strict=True)))
    return PortValue(vector_math("NORMALIZE", reduce(partial(vector_math, "ADD"), turned)))


def _behind(terms: Iterable[Input], /) -> Iterable[Expr]:
    """Finds every node some values come from."""
    return reachable((term for term in terms if isinstance(term, Expr)), lambda held: (term for _, term in held.inputs if isinstance(term, Expr)))


def _uv_maps(terms: Iterable[Input], /) -> frozenset[str]:
    """Names the UV maps some values are laid on, the drawn one blank."""
    return frozenset(str(held.members["uv_map"]) for held in _behind(terms) if held.kind is bpy.types.ShaderNodeUVMap)


def bitangent_of(chart: str, /) -> Expr:
    """Reads the direction across the tangent of a UV map."""
    return tangent_normal((0.5, 1.0, 0.5, 1.0), uv_map=chart)


# --- [ARITHMETIC]


def packed(components: tuple[Input[float], ...], /, *, color: bool = False) -> PortValue:
    """Combines scalars into a vector or color, keeping each one readable."""
    match components:
        case (value,):
            return PortValue(value)
        case (x, y):
            return PortValue(combine_xyz(x, y), components)
        case (x, y, z, *alpha) if len(alpha) < 2:
            return PortValue(combine_color(x, y, z, *alpha) if color else combine_xyz(x, y, z), components)
        case _:
            raise MaterialXError("unsupported MaterialX width", len(components))


def calculated(node: ReadNode, /) -> PortValue:
    """Places the Blender node that computes an operation, or one for each channel."""
    category, kind, inputs, terms, size = node.category, node.kind, node.inputs, node.terms, component_count(node.kind)
    match category, terms:
        case "constant", _:
            return inputs["value"]
        case "dot" | "transformmatrix", _:
            return inputs["in"]
        case "extract", {"index": int(index)}:
            return PortValue(inputs["in"].channel(index))
        case (("combine2" | "combine3" | "combine4"), _):
            return packed(tuple(held.channel(index) for name, held in inputs.items() for index in range(node.width(name))), color=node.is_colored)
        case "convert", {"in": term} if node.width("in") == size == 1:
            return PortValue(bool(term) if kind == "boolean" and not isinstance(term, Expr) else term)
        case "convert", {"in": term}:
            source, width = inputs["in"], node.width("in")
            if isinstance(term, Expr) and (size <= 3 <= width or (width == 2 and size == 3 and term.kind in _FLAT)):
                return PortValue(term, source.components[:size] if size < width else ())
            return packed(tuple(source.channel(0 if width == 1 else index) if width == 1 or index < width else float(index == 3) for index in range(size)), color=node.is_colored)
        case "dotproduct", {"in1": Expr() as whole, "in2": tuple(weights)} if any(numpy.allclose(float_values(weights[:3]), usual, atol=1e-6) for usual in (luma(), (1.0 / 3.0,) * 3)):
            return PortValue(whole, (vector_math("DOT_PRODUCT", whole, weights),))
        case "texcoord", {"index": 0}:
            return PortValue(uv_frame("")[0])
        case ("tangent" | "bitangent") as axis, {"space": str(space), "index": 0}:
            held = uv_frame("")[1] if axis == "tangent" else bitangent_of("")
            return PortValue(held if space == "world" else shading_vector(held, vector_type="VECTOR", to="OBJECT"))
        case "viewdirection", {"space": "world"}:
            return PortValue(vector_math("SCALE", Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Incoming", socket_type=bpy.types.NodeSocketVector), -1.0))
        case (("rotate2d" | "rotate3d"), _):
            value, clockwise, *axis = terms.values()
            return PortValue(vector_rotate(value, product(clockwise, -pi / 180.0), *axis))
        case "luminance", _:
            return PortValue(Expr.of(bpy.types.ShaderNodeRGBToBW, terms["in"], socket_type=bpy.types.NodeSocketFloat))
        case "invert", _ if size == 1:
            return PortValue(arithmetic("SUBTRACT", terms["amount"], terms["in"]))
        case (("ifequal" | "ifgreater" | "ifgreatereq"), _) if (picked := compared(node)) is not None:
            return picked
        case "rgbtohsv", _:
            source = Expr.of(bpy.types.ShaderNodeSeparateColor, terms["in"], members={"mode": "HSV"})
            return packed(tuple(source.at(name, bpy.types.NodeSocketFloat) for name in _CHANNELS), color=True)
        case "hsvtorgb", _:
            return PortValue(Expr.of(bpy.types.ShaderNodeCombineColor, *map(inputs["in"].channel, range(3)), members={"mode": "HSV"}, socket_type=bpy.types.NodeSocketColor))
        case _:
            pass
    if (row := next((row for row in OPERATIONS if _answers(row, node)), None)) is not None:
        given = (node.controls[name] for name in row.ports if name in terms)
        operands = (broadcast(term, bpy.types.NodeSocketVector) if isinstance(term, tuple) and row.returns == "vector3" else term for term in given)
        return PortValue(Expr.of(row.kind, *operands, *row.constants, members=row.members, socket=row.socket or 0, socket_type=SOCKET_TYPES[row.returns]))
    if size < 2:
        raise MaterialXError(category, kind, "Blender has no node like it")
    lanes = ({name: PortValue(held.channel(index)) if node.width(name) > 1 else held for name, held in inputs.items()} for index in range(size))
    return packed(tuple(calculated(replace(node, kind="float", inputs=lane, kinds=dict.fromkeys(lane, "float"))).channel(0) for lane in lanes), color=node.is_colored)


def _answers(row: Operation, node: ReadNode, /) -> bool:
    """Whether a row computes a node and reads its inputs, Vector Math taking two or three channels alike."""
    loose = {2, 3} if row.kind is bpy.types.ShaderNodeVectorMath else {3}
    if row.category != node.category or (row.returns != node.kind and not (row.returns == "vector3" and len(loose) > 1 and component_count(node.kind) in loose)):
        return False
    wanted = {name: loose if kind == "vector3" else {component_count(kind)} for name, _, kind in row.read(tuple(node.terms.get(name) for name in row.ports))}
    return all(node.width(name) in counts for name, counts in wanted.items()) and all(node.terms.get(name) == value for name, value in row.fixed.items())


def compared(node: ReadNode, /) -> PortValue | None:
    """Picks one of two values by how two numbers compare, or answers whether they do where the node holds no values to pick from."""
    left, right = node.terms["value1"], node.terms["value2"]
    held, other = node.inputs.get("in1", PortValue(1.0)), node.inputs.get("in2", PortValue(0.0))
    if isinstance(left, int | float) and isinstance(right, int | float):
        return held if {"ifequal": left == right, "ifgreater": left > right, "ifgreatereq": left >= right}[node.category] else other
    if component_count(node.kind) > 1:
        return None
    above = {"ifequal": math("COMPARE", left, right, 0.0), "ifgreater": math("GREATER_THAN", left, right), "ifgreatereq": 1.0 - math("LESS_THAN", left, right)}[node.category]
    plain = held.term == 1.0 and other.term == 0.0
    return PortValue(above if plain else mix(above, other.term, held.term, socket_type=bpy.types.NodeSocketFloat, clamp_factor=False, clamp_result=False))


# --- [COMPOSITION] ----------------------------------------------------------------------

READERS: Final[Mapping[str, Callable[[ReadNode], PortValue | None]]] = MappingProxyType({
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
