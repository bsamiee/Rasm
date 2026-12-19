"""Installs composed MaterialX graphs as editable Blender shaders."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from contextvars import ContextVar
from functools import cache, partial
from graphlib import CycleError, TopologicalSorter
from importlib import import_module
from itertools import chain
from math import e, pi
from pathlib import Path
from typing import Final, override, Protocol, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
from MaterialX.PyMaterialXCore import Color3, Color4, createDocument, getShaderNodes, LinearUnitConverter, Node, NodeGraph, Vector2, Vector3, Vector4
from MaterialX.PyMaterialXFormat import FilePath, loadLibraries, readFromXmlFileBase
from msgspec import Struct
from msgspec.structs import replace
import PyOpenColorIO

from rasm.imaging.color.identifiers import named_space
from rasm.imaging.color.processors import space_processor
from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.records.trees import reached

from ..data.ids.images import Tag
from ..data.ids.ownership import kept_block, retained
from ..data.lifecycle.identity import Identity
from ..data.rna.paths import rna_definition
from ..data.rna.properties import length_scale
from ..errors import attempt
from ..materials.closures import bsdf, displacement, mix_shader, product, surface, tangent_normal, uv_frame
from ..materials.textures import image_texture
from ..nodes.images import Loaded
from ..nodes.layout import arrange_tree
from ..nodes.terms import Expr, math, rgba, Scalar, Term, typed_mix, vector, xyz
from ..nodes.trees import emptied, tree_of
from ..render.color.spaces import working_space
from .shading import ar, authored_layer, blender_layer, color_space, COLORS, component, CONTEXT, geom, gf, GraphError, input_value, operation, sdf, sdr, shade, source, SURFACE, TYPES, usd, WIDTHS

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums
    from MaterialX.PyMaterialXCore import Document, Input, NodeDef, PortElement, ValueElement


# --- [MODELS] --------------------------------------------------------------------------------


class _MaterialImportContext(Protocol):
    def import_texture(self, asset_path: str, /) -> tuple[str, bool]: ...


class _SceneImportContext(Protocol):
    def get_stage(self) -> object: ...
    def get_prim_map(self) -> dict[object, list[bpy.types.ID]]: ...


class _Material(Struct, frozen=True):
    surface: Expr
    displacement: Expr | None = None


class _Value(Struct, frozen=True):
    term: Term
    components: tuple[Scalar, ...] = ()
    coordinates: frozenset[str | None] = frozenset()
    samples: frozenset[str | None] = frozenset()
    origin: object | None = None

    def channel(self, index: int, /) -> Scalar:
        match self.term, index:
            case _, position if position < len(self.components):
                return self.components[position]
            case Expr(socket_type=bpy.types.NodeSocketColor) as term, position if position < 3:
                return term[("Red", "Green", "Blue")[position]]
            case Expr(socket_type=bpy.types.NodeSocketVector) as term, position if position < 3:
                return term[("X", "Y", "Z")[position]]
            case tuple(components), position if isinstance(value := components[position], float):
                return value
            case term, 0:
                return _scalar(term)
            case _:
                raise GraphError("missing MaterialX component", index)


class _Packaged(Loaded, frozen=True, kw_only=True):
    @override
    def write(self, live: bpy.types.Node, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        return attempt(self.path, _LOCALIZE.get(), str(self.path)).bind(lambda file: Loaded(path=file[0], packed=file[1], tag=self.tag).write(live, identity, scope=scope))


# --- [OPERATIONS] ----------------------------------------------------------------------------

_LOCALIZE: Final[ContextVar[Callable[[str], tuple[str, bool]]]] = ContextVar("materialx_texture_localizer")
_ADDRESS: Final = {"periodic": "REPEAT", "clamp": "EXTEND", "constant": "CLIP", "mirror": "MIRROR"}
_FILTER: Final = {"closest": "Closest", "linear": "Linear", "cubic": "Cubic"}
_AXES: Final = ("tangent", "bitangent", "normal")
_DISTANCES: Final = {"transmission_depth": "centimeter", "subsurface_radius": "centimeter", "thin_film_thickness": "micron"}
_VALUE_PORTS: Final = {"mix": ("fg", "bg"), "rotate2d": ("in",), "rotate3d": ("in",), **dict.fromkeys(("ifequal", "ifgreater", "ifgreatereq"), ("in1", "in2"))}
_MATH: Final[dict[str, "rna_enums.NodeMathItems"]] = {
    "add": "ADD",
    "subtract": "SUBTRACT",
    "multiply": "MULTIPLY",
    "divide": "DIVIDE",
    "power": "POWER",
    "floor": "FLOOR",
    "ceil": "CEIL",
    "sqrt": "SQRT",
    "sign": "SIGN",
    "round": "ROUND",
    "trunc": "TRUNC",
    "atan2": "ARCTAN2",
    "absval": "ABSOLUTE",
    "min": "MINIMUM",
    "max": "MAXIMUM",
    "sin": "SINE",
    "cos": "COSINE",
    "tan": "TANGENT",
    "asin": "ARCSINE",
    "acos": "ARCCOSINE",
    "exp": "EXPONENT",
    "modulo": "FLOORED_MODULO",
}
_VECTOR: Final[dict[str, "rna_enums.NodeVecMathItems"]] = {
    **{mode.lower(): mode for mode in ("ADD", "SUBTRACT", "MULTIPLY", "DIVIDE", "NORMALIZE", "DISTANCE")},
    "absval": "ABSOLUTE",
    "dotproduct": "DOT_PRODUCT",
    "crossproduct": "CROSS_PRODUCT",
    "magnitude": "LENGTH",
    "min": "MINIMUM",
    "max": "MAXIMUM",
}


def _scalar(term: Term, /) -> Scalar:
    match term:
        case Expr() | float():
            return term
        case bool() | int():
            return float(term)
        case _:
            raise GraphError("expected a MaterialX scalar", term)


def _packed(components: tuple[Scalar, ...], /, *, color: bool) -> _Value:
    match components:
        case (value,):
            return _Value(value)
        case (x, y):
            return _Value(xyz(x, y), components)
        case (x, y, z) | (x, y, z, _):
            return _Value(rgba(x, y, z) if color else xyz(x, y, z), components)
        case _:
            raise GraphError("unsupported MaterialX width", len(components))


def _frame(axis: str, chart: str = "", /) -> Expr:
    match axis:
        case "normal":
            return Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)
        case "tangent":
            return uv_frame(chart)[1]
        case _:
            return tangent_normal((0.5, 1.0, 0.5, 1.0), uv_map=chart)


def _normal(inputs: Mapping[str, _Value], gain_width: int, chart: str, /) -> _Value:
    sample, scale = (inputs[key] for key in ("in", "scale"))
    flat = (0.5, 0.5, 1.0)
    gains = xyz(scale.channel(0), scale.channel(gain_width - 1), 1.0)
    mask = math("GREATER_THAN", vector("DOT_PRODUCT", sample.term, sample.term), 0.0)
    encoded = vector("MULTIPLY_ADD", vector("SUBTRACT", sample.term, flat), vector("SCALE", gains, mask), flat)
    authored = tuple(inputs[axis].term for axis in _AXES)
    match authored:
        case (None, None, None):
            return _Value(tangent_normal(encoded, uv_map=chart), coordinates=frozenset((None,)))
        case _:
            signed = _Value(vector("MULTIPLY_ADD", encoded, (2.0, 2.0, 2.0), (-1.0, -1.0, -1.0)))
            x, y, z = (vector("SCALE", term if term is not None else _frame(axis, chart), signed.channel(index)) for index, (axis, term) in enumerate(zip(_AXES, authored, strict=True)))
            return _Value(vector("NORMALIZE", vector("ADD", vector("ADD", x, y), z)), coordinates=frozenset((None,)))


def _mix(factor: Term, back: Term, front: Term, /) -> Term:
    match back, front:
        case Expr(socket_type=bpy.types.NodeSocketShader), Expr(socket_type=bpy.types.NodeSocketShader):
            return mix_shader(factor, back, front)
        case _:
            native = typed_mix(bpy.types.NodeSocketFloat, factor, back, front, blend="MIX")
            return replace(native, members={**native.members, "clamp_factor": False})


def _choose(name: str, operands: tuple[Term, ...], /) -> Term:
    left, right, yes, no = operands
    weight = {
        "ifequal": lambda: math("COMPARE", left, right, 0.0),
        "ifgreater": lambda: math("GREATER_THAN", left, right),
        "ifgreatereq": lambda: math("SUBTRACT", 1.0, math("LESS_THAN", left, right)),
    }[name]()
    return _mix(weight, no, yes)


@cache
def _scalar_operations() -> Mapping[str, Callable[[tuple[Term, ...]], Term]]:
    def lifted(mode: "rna_enums.NodeMathItems", /) -> Callable[[tuple[Term, ...]], Term]:
        return lambda values: math(mode, *values)

    return {name: lifted(mode) for name, mode in _MATH.items()} | {
        "clamp": lambda values: Expr.of(bpy.types.ShaderNodeClamp, *values),
        "smoothstep": lambda values: Expr.of(bpy.types.ShaderNodeMapRange, *values, 0.0, 1.0, members={"interpolation_type": "SMOOTHSTEP"}),
        "remap": lambda values: Expr.of(bpy.types.ShaderNodeMapRange, *values, members={"clamp": False}),
        "mix": lambda values: _mix(values[2], values[1], values[0]),
        "ln": lambda values: math("LOGARITHM", *values, e),
        "invert": lambda values: math("SUBTRACT", values[1], values[0]),
        **{name: partial(_choose, name) for name in ("ifequal", "ifgreater", "ifgreatereq")},
    }


def _rotate(value: Term, amount: Term, axis: Term = (0.0, 0.0, 1.0), /) -> Expr:
    return Expr(
        kind=bpy.types.ShaderNodeVectorRotate,
        inputs=(("Vector", value), ("Axis", axis), ("Angle", product(amount, -pi / 180.0))),
        members={"rotation_type": "AXIS_ANGLE"},
        socket=0,
        socket_type=bpy.types.NodeSocketVector,
    )


def _native(name: str, output: str, kind: object, inputs: Mapping[str, _Value], widths: Mapping[str, int], chart: str, /) -> _Value:
    size, color = _width(kind), kind in COLORS
    values = {key: value.term for key, value in inputs.items()}
    width = widths.get("in", 0)
    channel = component(name, output, width, index=values.get("index"))
    operation = _scalar_operations().get(name)
    significant = tuple(inputs[key] for key in _VALUE_PORTS.get(name, inputs))
    coordinates = frozenset(chain.from_iterable(value.coordinates for value in significant))
    samples = frozenset(chain.from_iterable(value.samples for value in significant))
    unknown = frozenset((None,))

    def carried(value: _Value) -> _Value:
        return replace(value, coordinates=coordinates, samples=samples)

    match name, values:
        case "constant", _:
            return inputs["value"]
        case _, _ if channel is not None:
            return carried(_Value(inputs["in"].channel(channel)))
        case "combine2" | "combine3" | "combine4", _:
            return carried(_packed(tuple(map(_scalar, values.values())), color=color))
        case "switch", {"which": (int() | float()) as selection}:
            return inputs.get(f"in{int(selection) + 1}", inputs["in1"])
        case "convert", {"in": value} if width == size == 1:
            match kind, value:
                case _, bool() | int() | float() if kind == TYPES.Bool:
                    return _Value(bool(value))
                case _, _ if kind == TYPES.Bool:
                    return carried(_Value(math("SUBTRACT", 1.0, math("COMPARE", value, 0.0, 0.0))))
                case _, _:
                    return carried(_Value(_scalar(value)))
        case "normalmap", _:
            return _normal(inputs, widths["scale"], chart)
        case "texcoord", {"index": 0}:
            return _Value(uv_frame("")[0], coordinates=frozenset(("",)))
        case "geompropvalue", {"geomprop": str(attribute), "default": 0 | (0.0, 0.0, 0.0) | (0.0, 0.0, 0.0, 0.0) | (0.0, 0.0, 0.0, 1.0)} if attribute and (0 < size < 4 or color):
            socket, shape = ("Color", bpy.types.NodeSocketColor) if color else ("Factor", bpy.types.NodeSocketFloat) if size == 1 else ("Vector", bpy.types.NodeSocketVector)
            node = Expr.of(bpy.types.ShaderNodeAttribute, socket=socket, socket_type=shape, members={"attribute_name": attribute, "attribute_type": "GEOMETRY"})
            components = (*(_Value(node).channel(index) for index in range(3)), node.at("Alpha")) if size == 4 else ()
            return _Value(node, components, coordinates=unknown)
        case "position", {"space": "object"}:
            return _Value(Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector), coordinates=unknown)
        case "position", {"space": "world"}:
            return _Value(Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector), coordinates=unknown)
        case ("normal", {"space": "world"}) | ("tangent" | "bitangent", {"space": "world", "index": 0}):
            return _Value(_frame(name), coordinates=unknown)
        case (("rotate2d" | "rotate3d"), _):
            return carried(_Value(_rotate(*values.values())))
        case "transformnormal" | "transformvector" | "transformpoint", {"in": term, "fromspace": str(origin), "tospace": str(target)} if {origin, target} <= {"world", "object"}:
            return carried(
                _Value(
                    Expr.of(
                        bpy.types.ShaderNodeVectorTransform,
                        term,
                        socket_type=bpy.types.NodeSocketVector,
                        members={"vector_type": name.removeprefix("transform").upper(), "convert_from": origin.upper(), "convert_to": target.upper()},
                    )
                )
            )
        case _, _ if name in _VECTOR and not color and max(widths.values(), default=0) in {2, 3} and (size == 3 or operation is None):
            return carried(_Value(vector(_VECTOR[name], *values.values())))
        case _, _ if operation is not None and size <= 1:
            return carried(_Value(operation(tuple(values.values()))))
        case _, _ if operation is not None and size > 1 and max(widths.values(), default=0) <= size:
            return carried(_packed(tuple(_scalar(operation(tuple(value.channel(index) if widths[key] > 1 else value.term for key, value in inputs.items()))) for index in range(size)), color=color))
        case _:
            raise GraphError("unsupported MaterialX operation", name, output, widths)


def _width(kind: object, /) -> int:
    return WIDTHS.get(kind, int(kind in {TYPES.Float, TYPES.Int, TYPES.Bool}))


def _terminal(port: object, /) -> tuple[object, ...]:
    producers = tuple(shade.Output.GetValueProducingAttributes(port, shaderOutputsOnly=True)) if port else ()
    match producers:
        case () if not port or not shade.Output.GetAttr(port).GetConnections():
            return ()
        case (_,):
            return producers
        case _:
            raise GraphError(shade.Output.GetAttr(port).GetPath(), "expected one composed MaterialX terminal", producers)


def _planner(*, copy_textures: bool) -> Callable[[object], Outcome[_Material]]:
    defaults = import_module("MaterialX.main")
    registry, config = sdr.Registry(), PyOpenColorIO.GetCurrentConfig()
    library, search = createDocument(), defaults.getDefaultDataSearchPath()
    loadLibraries(tuple(map(FilePath, defaults.getDefaultDataLibraryFolders())), search, library)
    distance_type = library.getUnitTypeDef("distance")
    if distance_type is None:
        raise GraphError("MaterialX library has no distance unit type")
    units = LinearUnitConverter.create(distance_type).getUnitScale()
    shader_kind = bpy.types.ShaderNodeBsdfOpenPBR
    with bpy.data.temp_data() as data:
        node = data.node_groups.new(shader_kind.__name__, rna_definition(bpy.types.ShaderNodeTree).identifier).nodes.new(rna_definition(shader_kind).identifier)
        sockets = {socket.identifier.lower().replace(" ", "_"): socket.identifier for socket in node.inputs}

    @cache
    def document(path: str, /) -> "Document":
        source = createDocument()
        readFromXmlFileBase(source, FilePath(path), search)
        source.setDataLibrary(library)
        return source

    def declared_unit(attr: object, /) -> str:
        declared = usd.Attribute.GetCustomDataByKey(attr, "unit")
        layer = authored_layer(attr)
        path = str(sdf.Layer.realPath.__get__(layer))
        if isinstance(declared, str) or not path or sdf.Layer.GetFileFormat(layer) != sdf.FileFormat.FindByExtension("mtlx"):
            return declared if isinstance(declared, str) else ""
        source = document(path)
        spec = next(spec for spec in usd.Attribute.GetPropertyStack(attr) if spec.layer == layer)
        names = spec.path.GetPrimPath().pathString.strip("/").split("/")
        original = next((node for index in range(len(names)) if isinstance(node := source.getDescendant("/".join(names[index:])), Node)), None)
        if original is None:
            return ""
        fields: tuple[ValueElement | None, ...]
        match original.getCategory(), shade.Input(attr):
            case "surfacematerial", port if port:
                fields = tuple(node.getInput(port.GetBaseName()) for node in getShaderNodes(original))
            case _, port if port:
                fields = (original.getInput(port.GetBaseName()),)
            case "constant", _:
                fields = (original.getInput("value"),)
            case _:
                fields = (original.getOutput(shade.Output(attr).GetBaseName()),)
        match tuple(dict.fromkeys(unit for value in fields if value is not None and (unit := value.getActiveUnit()))):
            case (unit,):
                return unit
            case ():
                return ""
            case names:
                raise GraphError(usd.Attribute.GetPath(attr), "ambiguous MaterialX distance units", names)

    @cache
    def charts(stage: object, /) -> frozenset[str]:
        return frozenset(
            uv.GetPrimvarName()
            for prim in usd.Stage.Traverse(stage)
            if geom.Mesh(prim)
            for uv in geom.PrimvarsAPI(prim).FindPrimvarsWithInheritance()
            if uv.GetTypeName() in {TYPES.TexCoord2fArray, TYPES.Float2Array} and uv.GetInterpolation() in {geom.Tokens.vertex, geom.Tokens.faceVarying, geom.Tokens.varying}
        )

    @cache
    def processor(space: str, /) -> PyOpenColorIO.CPUProcessor:
        match space_processor(config, space, working_space()):
            case Ok(cpu):
                return cpu
            case Error(faults):
                raise GraphError(faults)

    def literal(value: object, kind: object, origin: object | None = None, /, *, space: str = "", geomprop: str = "") -> _Value:
        match value:
            case None if geomprop == "UV0":
                return _Value(uv_frame("")[0], coordinates=frozenset(("",)))
            case None | bool() | int() | float() | str():
                return _Value(value, origin=origin)
            case sdf.AssetPath():
                path = value.resolvedPath or (shade.UdimUtils.ResolveUdimPath(value.path, authored_layer(origin)) if origin is not None and shade.UdimUtils.IsUdimIdentifier(value.path) else "")
                if value.path and not path:
                    raise GraphError("unresolved MaterialX image asset", value.path)
                return _Value(path, origin=origin)
            case gf.Vec2f() | gf.Vec3f() | gf.Vec4f() | Vector2() | Vector3() | Vector4() | Color3() | Color4():
                channels = tuple(value[index] for index in range(len(value)))
                encoding = space or (color_space(origin) if origin is not None and kind in COLORS else "")
                converted = (*processor(encoding).applyRGB(list(channels[:3])), *channels[3:]) if encoding and encoding != PyOpenColorIO.ROLE_DATA else channels
                padded = (*converted, 0.0) if len(converted) == 2 else converted
                return _Value((*padded, 1.0) if kind == TYPES.Color3f else padded, origin=origin)
            case _:
                raise GraphError("unsupported MaterialX literal", value)

    def image(kind: object, inputs: Mapping[str, _Value], encoding: str, /) -> _Value:
        filename, coordinates = (inputs[key] for key in ("file", "texcoord"))
        path = filename.term or ""
        address_u, address_v, sample = (inputs[key].term for key in ("uaddressmode", "vaddressmode", "filtertype"))
        if not isinstance(path, str) or not isinstance(address_u, str) or address_u != address_v or not isinstance(sample, str):
            raise GraphError("MaterialX image requires static file and matching U/V address modes")
        if any(inputs[key].term not in {"", None} for key in ("layer", "framerange")) or inputs["frameoffset"].term != 0 or inputs["frameendaction"].term != "constant":
            raise GraphError("MaterialX image layer or frame sequence")
        if not path:
            return inputs["default"]
        if ar.IsPackageRelativePath(path) and not copy_textures:
            raise GraphError("MaterialX image requires package texture import", path)
        space = color_space(filename.origin, explicit=encoding, inherit=kind in COLORS) if filename.origin is not None else encoding
        space = space or (PyOpenColorIO.ROLE_DATA if kind not in COLORS else "")
        tag = named_space(config, space).map(PyOpenColorIO.ColorSpace.getName) if space else NOTHING
        if space and tag.is_none():
            raise GraphError("unknown MaterialX color space", space)
        carrier = _Packaged if ar.IsPackageRelativePath(path) else Loaded
        node = image_texture(
            carrier(path=path, tag=Tag(space=tag, alpha=Some("CHANNEL_PACKED"))),
            uv_frame("")[0] if coordinates.term is None else coordinates.term,
            members={"extension": _ADDRESS[address_u], "interpolation": _FILTER[sample]},
        )
        sampled = _Value(node, (*(_Value(node).channel(index) for index in range(3)), node.at("Alpha")))
        size = _width(kind)
        projected = sampled if kind in COLORS else _packed(tuple(sampled.channel(index) for index in range(size)), color=False)
        origins = frozenset(("",)) if coordinates.term is None else coordinates.coordinates or frozenset((None,))
        return replace(projected, coordinates=frozenset((None,)), samples=origins)

    def translated(declaration: "NodeDef", output: str, kind: object, inputs: Mapping[str, _Value], widths: Mapping[str, int], /) -> _Value:
        name = declaration.getNodeString()
        if name == "image":
            return image(kind, inputs, "")
        try:
            return _native(name, output, kind, inputs, widths, "")
        except GraphError:
            implementation = declaration.getImplementation()
            if not isinstance(implementation, NodeGraph) or (result := implementation.getActiveOutput(output)) is None:
                raise

            def connected(port: "PortElement", /) -> _Value:
                node = port.getConnectedNode()
                if node is None:
                    raise GraphError(port.getNamePath(), "MaterialX implementation output has no producer")
                return evaluate(node.getName(), port.getOutputString())

            @cache
            def evaluate(node_name: str, selected: str, /) -> _Value:
                node = implementation.getNode(node_name)
                definition = node.getNodeDef() if node is not None else None
                if node is None or definition is None:
                    raise GraphError(implementation.getNamePath(), "missing MaterialX implementation node definition", node_name)
                chosen = definition.getActiveOutput(selected) if selected else next(iter(definition.getActiveOutputs()))
                if chosen is None:
                    raise GraphError(node.getNamePath(), "missing MaterialX implementation output", selected)
                ports = definition.getActiveInputs()
                kinds = {port.getName(): _kind(port.getType()) for port in ports}

                def bound(port: "Input", /) -> _Value:
                    authored = node.getInput(port.getName())
                    match authored:
                        case _ if authored is not None and (interface := authored.getInterfaceName()):
                            return inputs[interface]
                        case _ if authored is not None and authored.getConnectedNode() is not None:
                            return connected(authored)
                        case _:
                            item = authored if authored is not None else port
                            return literal(
                                item.getValue(), kinds[port.getName()], space=item.getActiveColorSpace() if kinds[port.getName()] in COLORS else "", geomprop=port.getDefaultGeomPropString()
                            )

                return translated(definition, chosen.getName(), _kind(chosen.getType()), {port.getName(): bound(port) for port in ports}, {key: _width(held) for key, held in kinds.items()})

            return connected(result)

    @cache
    def declaration(definition: object, /) -> "NodeDef | None":
        return library.getNodeDef(sdr.ShaderNode.GetIdentifier(definition))

    def graph(roots: tuple[object, ...], stage: object, /) -> tuple[Term, ...]:
        scene = bpy.context.scene
        scene_scale = length_scale(scene.unit_settings) if scene is not None else units["meter"]

        @cache
        def bound(attr: object, /) -> tuple[object, str, "NodeDef", Mapping[str, tuple[object, object | None]]]:
            shader, definition, output = operation(registry, attr)
            schema = declaration(definition)
            if schema is None:
                raise GraphError(usd.Attribute.GetPath(attr), "missing MaterialX definition", sdr.ShaderNode.GetIdentifier(definition))
            name = schema.getNodeString()
            names = tuple(port.getName() for port in schema.getActiveInputs())
            extras = {port.GetBaseName() for port in shade.Shader.GetInputs(shader)} - set(names) - ({"sourceColorSpace"} if name == "image" else set())
            if extras:
                raise GraphError(usd.Attribute.GetPath(attr), "unregistered MaterialX input", sorted(extras))
            explicit = usd.Prim.GetCustomDataByKey(shade.Shader.GetPrim(shader), "blender:normalChart") if name == "normalmap" else None
            hidden = {"tangent", "bitangent"} if isinstance(explicit, str) else set()
            return shader, output, schema, {key: (None, None) if key in hidden else input_value(shader, definition, key) for key in names}

        def dependencies(attr: object, /) -> tuple[object, ...]:
            return tuple(origin for _, origin in bound(attr)[3].values() if origin is not None and shade.Output(origin))

        def build(attr: object, resolved: Callable[[object], _Value], /) -> _Value:
            shader, output, schema, arguments = bound(attr)
            name = schema.getNodeString()
            kind = usd.Attribute.GetTypeName(attr)
            ports = {port.getName(): port for port in schema.getActiveInputs()}
            kinds = {key: _kind(port.getType()) for key, port in ports.items()}
            inputs = {
                key: (replace(resolved(origin), origin=origin) if origin is not None and shade.Output(origin) else literal(value, kinds[key], origin, geomprop=ports[key].getDefaultGeomPropString()))
                for key, (value, origin) in arguments.items()
            }
            values = {key: value.term for key, value in inputs.items()}

            def distance(key: str, term: Term, unit: str, target: float, /) -> Term:
                origin = inputs[key].origin or attr
                consumer = shade.Shader.GetInput(shader, key)
                authored = (declared_unit(consumer.GetAttr()) if consumer else "") or declared_unit(origin)
                native = blender_layer(authored_layer(origin))
                scale = geom.GetStageMetersPerUnit(stage) if unit and unit != "micron" and native and not authored else units[authored or unit] if authored or unit else target
                return term if scale == target else product(term, scale / target)

            match name:
                case _ if name == SURFACE:
                    return _Value(
                        bsdf(
                            {
                                sockets[key]: distance(key, term, _DISTANCES[key], units["micron"] if key == "thin_film_thickness" else scene_scale) if key in _DISTANCES else term
                                for key, term in values.items()
                                if term is not None
                            },
                            kind=shader_kind,
                        )
                    )
                case "displacement":
                    target = scene_scale if usd.Stage.GetRootLayer(stage).GetFileFormat() == sdf.FileFormat.FindByExtension("mtlx") else geom.GetStageMetersPerUnit(stage)
                    height, scale = values["displacement"], distance("displacement", values["scale"], "", target)
                    return _Value(
                        displacement(height, scale=scale)
                        if _width(kinds["displacement"]) == 1
                        else Expr.of(bpy.types.ShaderNodeVectorDisplacement, height, 0.0, scale, socket_type=bpy.types.NodeSocketVector, members={"space": "TANGENT"})
                    )
                case "geompropvalue" if kind == TYPES.Float2 and isinstance(key := values["geomprop"], str) and key in charts(stage) and values["default"] == (0.0, 0.0, 0.0):
                    return _Value(uv_frame(key)[0], coordinates=frozenset((key,)))
                case "normalmap":
                    explicit = usd.Prim.GetCustomDataByKey(shade.Shader.GetPrim(shader), "blender:normalChart")
                    infer = blender_layer(authored_layer(attr)) and any(values[axis] is None for axis in _AXES[:2])
                    origins = (explicit,) if isinstance(explicit, str) else tuple(inputs["in"].samples) if infer else ()
                    match origins:
                        case ():
                            return _normal(inputs, _width(kinds["scale"]), "")
                        case (str(chart),):
                            return _normal(inputs, _width(kinds["scale"]), chart)
                        case _:
                            raise GraphError("normal texture requires one identifiable UV chart", origins)
                case "image":
                    authored = source(shade.Shader.GetInput(shader, "sourceColorSpace"))
                    encoding = usd.Attribute.Get(authored) if authored is not None else ""
                    if not isinstance(encoding, str):
                        raise GraphError("invalid MaterialX image color space", encoding)
                    return image(kind, inputs, encoding)
                case _:
                    return translated(schema, output, kind, inputs, {key: _width(held) for key, held in kinds.items()})

        @cache
        def resolved(attr: object, /) -> _Value:
            try:
                return build(attr, resolved)
            except (GraphError, KeyError) as cause:
                raise GraphError(usd.Attribute.GetPath(attr), *cause.args) from cause

        try:
            values = {attr: resolved(attr) for attr in TopologicalSorter({attr: dependencies(attr) for attr in reached(roots, dependencies)}).static_order()}
        except CycleError as cause:
            raise GraphError("cyclic MaterialX graph", tuple(map(usd.Attribute.GetPath, cause.args[1]))) from cause
        return tuple(values[root].term for root in roots)

    @cache
    def planned(material: object, /) -> Outcome[_Material]:
        path = str(shade.Material.GetPath(material))
        try:
            roots = _terminal(shade.Material.GetSurfaceOutput(material, CONTEXT))
            if not roots:
                return Error(Fault.of(Reason.ABSENT, path, member="MaterialX surface output"))
            offset = _terminal(shade.Material.GetDisplacementOutput(material, CONTEXT))
            if volume := _terminal(shade.Material.GetVolumeOutput(material, CONTEXT)):
                return Error(Fault.of(Reason.OUTSIDE, str(usd.Attribute.GetPath(volume[0])), member="editable MaterialX volume"))
            match graph((*roots, *offset), shade.Material.GetPrim(material).GetStage()):
                case (Expr(socket_type=bpy.types.NodeSocketShader) as shader,):
                    return Ok(_Material(shader))
                case (Expr(socket_type=bpy.types.NodeSocketShader) as shader, Expr(socket_type=bpy.types.NodeSocketVector) as relief):
                    return Ok(_Material(shader, relief))
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, path, member="editable Blender material terminals"))
        except (GraphError, KeyError, RuntimeError, TypeError) as cause:
            return Error(Fault.of(Reason.OUTSIDE, path, cause, member="editable MaterialX graph"))

    return planned


@cache
def _kind(kind: str, /) -> object:
    return {
        "float": TYPES.Float,
        "integer": TYPES.Int,
        "boolean": TYPES.Bool,
        "color3": TYPES.Color3f,
        "color4": TYPES.Color4f,
        "vector2": TYPES.Float2,
        "vector3": TYPES.Float3,
        "vector4": TYPES.Float4,
    }.get(kind, kind)


def _installed(material: bpy.types.Material, plan: _Material, identity: Identity, /) -> Outcome[bpy.types.Material]:
    def install(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.Material]:
        before = frozenset(tree.nodes)
        if any(isinstance(node, bpy.types.ShaderNodeOutputMaterial) and node.inputs is not None and any(socket.is_linked for socket in node.inputs) for node in before):
            return Error(Fault.of(Reason.OUTSIDE, material, "a connected material output", member="an unbound material output"))
        with ExitStack() as changes:
            changes.callback(lambda: seq.iter(tree.nodes.remove)(tuple(node for node in tree.nodes if node not in before)))
            result = surface(material, plan.surface, identity, displacement=plan.displacement, method="DISPLACEMENT" if plan.displacement is not None else None, scope=Some(changes))
            return retained(result.bind(lambda held: Ok(held) if before else arrange_tree(tree, identity).map(lambda _: held)), changes)

    return tree_of(material).bind(install)


def imported(path: Path, identity: Identity, /, *, material_path: str | None = None) -> Outcome[bpy.types.Material]:
    """Installs a standalone MaterialX material in an editable Blender node tree."""

    def selected() -> tuple[object, ...]:
        stage = usd.Stage.Open(str(path))
        prims = (stage.GetPrimAtPath(material_path),) if material_path is not None else stage.Traverse()
        return tuple(material for prim in prims if (material := shade.Material(prim)))

    def install(materials: tuple[object, ...], /) -> Outcome[bpy.types.Material]:
        match materials:
            case (material,):
                return _planner(copy_textures=False)(material).bind(
                    lambda plan: kept_block(
                        attempt(path, bpy.data.materials.new, shade.Material.GetPrim(material).GetName()), lambda held: emptied(held).bind(lambda _: _installed(held, plan, identity))
                    )
                )
            case _:
                return Error(Fault.of(Reason.OUTSIDE, path, tuple(map(str, map(shade.Material.GetPath, materials))), member=material_path or "one MaterialX material"))

    return attempt(path, selected).bind(install)


def import_hook(identity: Identity, /, *, copy_textures: bool, report: Callable[[str, Faults | None], None]) -> type[bpy.types.USDHook]:
    """Builds a USD hook that installs editable MaterialX shaders."""
    planned = _planner(copy_textures=copy_textures)
    installed: dict[object, Outcome[bpy.types.Material]] = {}

    def poll(_context: _MaterialImportContext, material: object, /) -> bool:
        return planned(material).is_ok()

    def install(context: _MaterialImportContext, material: bpy.types.Material, source: object, /) -> bool:
        token = _LOCALIZE.set(cache(context.import_texture))
        try:
            result = planned(source).bind(lambda plan: _installed(material, plan, identity))
            installed[shade.Material.GetPath(source)] = result
            return result.is_ok()
        finally:
            _LOCALIZE.reset(token)

    def completed(context: _SceneImportContext, /) -> bool:
        stage = context.get_stage()
        imported = {path for path, ids in context.get_prim_map().items() if any(isinstance(held, bpy.types.Material) for held in ids)}

        def result(path: object, /) -> Faults | None:
            match installed.get(path):
                case Ok():
                    return None
                case Error(faults):
                    return faults
                case _:
                    match planned(shade.Material(usd.Stage.GetPrimAtPath(stage, path))):
                        case Error(faults):
                            return faults
                        case _:
                            return Fault.of(Reason.FAILED, str(path), "Blender skipped editable material installation")

        seq.iter(lambda path: report(str(path), result(path)))(imported | installed.keys())
        return True

    name = identity.name(bpy.types.USDHook, "open_pbr")
    return type(
        name,
        (bpy.types.USDHook,),
        {"bl_idname": name, "bl_label": "MaterialX Surface", "material_import_poll": staticmethod(poll), "on_material_import": staticmethod(install), "on_import": staticmethod(completed)},
    )


__all__ = ["import_hook", "imported"]
