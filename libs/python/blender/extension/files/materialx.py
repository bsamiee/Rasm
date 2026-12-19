"""Installs composed MaterialX graphs as editable Blender shaders."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from contextvars import ContextVar
from functools import cache, partial
from graphlib import CycleError, TopologicalSorter
from itertools import chain, starmap
from math import e, pi
from pathlib import Path
from typing import Final, Literal, override, Protocol, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
from MaterialX.PyMaterialXCore import (
    BSDF_TYPE_STRING,
    Color3,
    Color4,
    DISPLACEMENT_SHADER_TYPE_STRING,
    EDF_TYPE_STRING,
    Input,
    LinearUnitConverter,
    Node,
    NodeGraph,
    SURFACE_SHADER_TYPE_STRING,
    ValueElement,
    VDF_TYPE_STRING,
    Vector2,
    Vector3,
    Vector4,
    VOLUME_SHADER_TYPE_STRING,
)
from msgspec import Struct
from msgspec.structs import replace
import PyOpenColorIO

from rasm.blender.data.ids.images import Tag
from rasm.blender.data.ids.ownership import kept_block, retained
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.rna.paths import rna_definition
from rasm.blender.data.rna.properties import length_scale
from rasm.blender.errors import attempt
from rasm.blender.files.shading import (
    ar,
    authored_layer,
    blender_layer,
    color_space,
    component,
    CONTEXT,
    geom,
    gf,
    graph_values,
    GraphError,
    sdf,
    sdr,
    selected_output,
    shade,
    shader_definition,
    source,
    SURFACE,
    TYPES,
    usd,
)
from rasm.blender.materials.closures import bsdf, bump, conductor_bsdf, displacement, mix_shader, product, surface, tangent_normal, unit_factor, uv_frame
from rasm.blender.materials.textures import image_texture
from rasm.blender.nodes.images import Loaded
from rasm.blender.nodes.layout import arrange_tree
from rasm.blender.nodes.terms import broadcast_term, Expr, math, rgba, Scalar, Term, typed_mix, vector, xyz
from rasm.blender.nodes.trees import emptied, tree_of
from rasm.blender.render.color.spaces import working_space
from rasm.imaging.color.identifiers import named_space
from rasm.imaging.color.processors import space_processor
from rasm.imaging.files.materialx_source import materialx_document, materialx_filename, materialx_library, materialx_search
from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.records.trees import reached

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums
    from MaterialX.PyMaterialXCore import NodeDef, Output, PortElement


# --- [MODELS] --------------------------------------------------------------------------------


class _MaterialImportContext(Protocol):
    def import_texture(self, asset_path: str, /) -> tuple[str, bool]: ...


class _SceneImportContext(Protocol):
    def get_stage(self) -> object: ...
    def get_prim_map(self) -> dict[object, list[bpy.types.ID]]: ...


class _Material(Struct, frozen=True):
    surface: Expr | None = None
    displacement: Expr | None = None
    volume: Expr | None = None
    method: Literal["BUMP", "DISPLACEMENT", "BOTH"] | None = None
    faults: Faults | None = None


class _Height(Struct, frozen=True):
    height: Term
    strength: Term


class _Value(Struct, frozen=True):
    value: Term | _Height
    components: tuple[Scalar, ...] = ()
    coordinates: frozenset[str | None] = frozenset()
    samples: frozenset[str | None] = frozenset()
    origin: object | None = None
    encoding: str = ""
    unit: str = ""

    @property
    def term(self) -> Term:
        match self.value:
            case _Height():
                raise GraphError("heighttonormal requires its Blender normalmap consumer")
            case value:
                return value

    def channel(self, index: int, /) -> Scalar:
        match self.term, index:
            case _, position if position < len(self.components):
                return self.components[position]
            case Expr(socket_type=bpy.types.NodeSocketColor) as term, position if position < 3:
                return term[("Red", "Green", "Blue")[position]]
            case Expr(socket_type=bpy.types.NodeSocketVector) as term, position if position < 3:
                return term[("X", "Y", "Z")[position]]
            case tuple(components), position if position < len(components) and isinstance(value := components[position], float):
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
    **{mode.lower(): mode for mode in ("ADD", "SUBTRACT", "MULTIPLY", "DIVIDE", "POWER", "FLOOR", "CEIL", "SQRT", "SIGN", "ROUND", "TRUNC")},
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
            return _Value(rgba(x, y, z, *components[3:]) if color else xyz(x, y, z), components)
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


def _normal(inputs: Mapping[str, _Value], gain_width: int, chart: str, /, *, base: Literal["ORIGINAL", "DISPLACED"] | None = None, invert: object = None, filter_width: object = None) -> _Value:
    sample, scale = (inputs[key] for key in ("in", "scale"))
    normal, tangent, bitangent = (inputs[key].term for key in ("normal", "tangent", "bitangent"))
    match sample.value, scale.term:
        case _Height(height, strength), distance if gain_width == 1 and tangent is None and bitangent is None and isinstance(invert, bool):
            return _Value(
                bump(
                    height,
                    distance=product(distance, -1.0) if invert else distance,
                    strength=strength,
                    normal=normal,
                    filter_width=float(filter_width) if isinstance(filter_width, int | float) else None,
                    invert=invert,
                ),
                coordinates=frozenset((None,)),
            )
    flat = (0.5, 0.5, 1.0)
    gains = xyz(scale.channel(0), scale.channel(gain_width - 1), 1.0)
    mask = math("GREATER_THAN", vector("DOT_PRODUCT", sample.term, sample.term), 0.0)
    encoded = vector("MULTIPLY_ADD", vector("SUBTRACT", sample.term, flat), vector("SCALE", gains, mask), flat)
    authored = tangent, bitangent, normal
    match authored:
        case (None, None, None):
            return _Value(tangent_normal(encoded, uv_map=chart, base=base), coordinates=frozenset((None,)))
        case _:
            signed = _Value(vector("MULTIPLY_ADD", encoded, (2.0, 2.0, 2.0), (-1.0, -1.0, -1.0)))
            x, y, z = (vector("SCALE", term if term is not None else _frame(axis, chart), signed.channel(index)) for index, (axis, term) in enumerate(zip(_AXES, authored, strict=True)))
            return _Value(vector("NORMALIZE", vector("ADD", vector("ADD", x, y), z)), coordinates=frozenset((None,)))


def _mix(factor: Term, back: Term, front: Term, /) -> Term:
    match back, front:
        case Expr(socket_type=bpy.types.NodeSocketShader), Expr(socket_type=bpy.types.NodeSocketShader):
            return mix_shader(factor, back, front)
        case (Expr(socket_type=bpy.types.NodeSocketShader), None) | (None, Expr(socket_type=bpy.types.NodeSocketShader)):
            return Expr.of(bpy.types.ShaderNodeMixShader, factor, back, front, socket_type=bpy.types.NodeSocketShader)
        case None, None:
            return None
        case _:
            native = typed_mix(bpy.types.NodeSocketFloat, factor, back, front, blend="MIX")
            return replace(native, members={**native.members, "clamp_factor": False})


def _add_shader(*terms: Term) -> Term:
    match tuple(term for term in terms if term is not None):
        case ():
            return None
        case (term,):
            return term
        case present:
            return Expr.of(bpy.types.ShaderNodeAddShader, *present, socket_type=bpy.types.NodeSocketShader)


def _choose(name: str, values: tuple[Term, ...], /) -> Term:
    left, right, yes, no = values
    weight = {
        "ifequal": lambda: math("COMPARE", left, right, 0.0),
        "ifgreater": lambda: math("GREATER_THAN", left, right),
        "ifgreatereq": lambda: math("SUBTRACT", 1.0, math("LESS_THAN", left, right)),
    }[name]()
    return _mix(weight, no, yes)


@cache
def _scalar_operations() -> Mapping[str, Callable[[tuple[Term, ...]], Term]]:
    def native(mode: "rna_enums.NodeMathItems", values: tuple[Term, ...], /) -> Expr:
        return math(mode, *values)

    return {name: partial(native, mode) for name, mode in _MATH.items()} | {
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


def _native(name: str, output: str, kind: str, inputs: Mapping[str, _Value], widths: Mapping[str, int], /) -> _Value:
    size, color = _width(kind), kind.startswith("color")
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
                case "boolean", bool() | int() | float():
                    return _Value(bool(value))
                case "boolean", _:
                    return carried(_Value(math("SUBTRACT", 1.0, math("COMPARE", value, 0.0, 0.0))))
                case "integer", bool() | int() | float():
                    return _Value(int(value))
                case "integer", _:
                    return carried(_Value(math("TRUNC", value)))
                case _, _:
                    return carried(_Value(_scalar(value)))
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


def _width(kind: str, /) -> int:
    return int(kind[-1]) if kind[:-1] in {"color", "vector"} else int(kind in {"float", "integer", "boolean"})


def _terminal(port: object, /) -> object | None:
    producers: tuple[object, ...] = tuple(shade.Output.GetValueProducingAttributes(port, shaderOutputsOnly=True)) if port else ()
    match producers:
        case () if not port or not shade.Output.GetAttr(port).GetConnections():
            return None
        case (producer,):
            return producer
        case _:
            raise GraphError(shade.Output.GetAttr(port).GetPath(), "expected one composed MaterialX terminal", producers)


def _planner(*, copy_textures: bool) -> tuple[Callable[[object], Outcome[_Material]], Callable[[Node], Outcome[_Material]]]:
    config = PyOpenColorIO.GetCurrentConfig()
    library, search, registry = materialx_library(), materialx_search(), sdr.Registry()
    units = LinearUnitConverter.create(library.getUnitTypeDef("distance")).getUnitScale()
    scene = bpy.context.scene
    scene_scale = length_scale(scene.unit_settings) if scene is not None else units["meter"]
    shader_kind = bpy.types.ShaderNodeBsdfOpenPBR
    with bpy.data.temp_data() as data:
        node = data.node_groups.new(shader_kind.__name__, rna_definition(bpy.types.ShaderNodeTree).identifier).nodes.new(rna_definition(shader_kind).identifier)
        sockets = {socket.identifier.lower().replace(" ", "_"): socket.identifier for socket in node.inputs}

    document = cache(materialx_document)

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

    def literal(value: object, kind: str, origin: object | None = None, /, *, item: ValueElement | None = None, geomprop: str = "") -> _Value:
        encoding = item.getActiveColorSpace() if item is not None else ""
        unit = (item.getUnit() or item.getActiveUnit()) if item is not None else ""
        match value:
            case None if geomprop == "UV0":
                return _Value(uv_frame("")[0], coordinates=frozenset(("",)))
            case "" if kind in {BSDF_TYPE_STRING, EDF_TYPE_STRING, VDF_TYPE_STRING, SURFACE_SHADER_TYPE_STRING, VOLUME_SHADER_TYPE_STRING, DISPLACEMENT_SHADER_TYPE_STRING}:
                return _Value(None, origin=origin)
            case str() if item is not None and item.getType() == "filename":
                return _Value(materialx_filename(item, search), origin=origin, encoding=encoding)
            case None | bool() | int() | float() | str():
                return _Value(value, origin=origin, unit=unit)
            case sdf.AssetPath():
                path = value.resolvedPath or (shade.UdimUtils.ResolveUdimPath(value.path, authored_layer(origin)) if origin is not None and shade.UdimUtils.IsUdimIdentifier(value.path) else "")
                if value.path and not path:
                    raise GraphError("unresolved MaterialX image asset", value.path)
                return _Value(path, origin=origin, encoding=encoding)
            case gf.Vec2f() | gf.Vec3f() | gf.Vec4f() | Vector2() | Vector3() | Vector4() | Color3() | Color4():
                channels = tuple(value[index] for index in range(len(value)))
                space = ((color_space(origin) if origin is not None else "") or encoding) if kind.startswith("color") else ""
                converted = (*processor(space).applyRGB(list(channels[:3])), *channels[3:]) if space and space != PyOpenColorIO.ROLE_DATA else channels
                padded = (*converted, 0.0) if len(converted) == 2 else converted
                return _Value((*padded, 1.0) if kind == "color3" else padded, origin=origin, unit=unit)
            case _:
                raise GraphError("unsupported MaterialX literal", value)

    def authored_value(port: "PortElement", /) -> _Value:
        return literal(port.getValue(), port.getType(), item=port, geomprop=port.getDefaultGeomPropString() if isinstance(port, Input) else "")

    def image(kind: str, inputs: Mapping[str, _Value], encoding: str, /) -> _Value:
        filename, coordinates = (inputs[key] for key in ("file", "texcoord"))
        path = filename.term or ""
        address_u, address_v, sample = (inputs[key].term for key in ("uaddressmode", "vaddressmode", "filtertype"))
        if not isinstance(path, str) or not isinstance(address_u, str) or address_u != address_v or not isinstance(sample, str):
            raise GraphError("MaterialX image requires static file and matching U/V address modes")
        if any(inputs[key].term not in {"", None} for key in ("layer", "framerange")) or inputs["frameoffset"].term != 0 or inputs["frameendaction"].term != "constant":
            raise GraphError("MaterialX image layer or frame sequence")
        if not path:
            return inputs["default"]
        packaged = ar.IsPackageRelativePath(path)
        if packaged and not copy_textures:
            raise GraphError("MaterialX image requires package texture import", path)
        origin = filename.origin
        space = color_space(origin, explicit=encoding, inherit=False) if origin is not None else encoding
        color = kind.startswith("color")
        space = space or (filename.encoding or (color_space(origin) if origin is not None else "") if color else PyOpenColorIO.ROLE_DATA)
        tag = named_space(config, space).map(PyOpenColorIO.ColorSpace.getName) if space else NOTHING
        if space and tag.is_none():
            raise GraphError("unknown MaterialX color space", space)
        carrier = _Packaged if packaged else Loaded
        node = image_texture(
            carrier(path=path, tag=Tag(space=tag, alpha=Some("CHANNEL_PACKED"))),
            uv_frame("")[0] if coordinates.term is None else coordinates.term,
            members={"extension": _ADDRESS[address_u], "interpolation": _FILTER[sample]},
        )
        sampled = _Value(node, (*(_Value(node).channel(index) for index in range(3)), node.at("Alpha")))
        size = _width(kind)
        border = inputs["default"]
        if address_u == "constant" and any(border.channel(index) != 0.0 for index in range(size)):
            raise GraphError("nonzero MaterialX image border cannot be represented by Blender Clip", path)
        projected = sampled if color else _packed(tuple(sampled.channel(index) for index in range(size)), color=False)
        origins = frozenset(("",)) if coordinates.term is None else coordinates.coordinates or frozenset((None,))
        return replace(projected, coordinates=frozenset((None,)), samples=origins)

    def translated(declaration: "NodeDef", output: "Output", operand: Callable[[Input], _Value], /, *, attr: object = None, shader: object = None) -> _Value:
        name, kind = declaration.getNodeString(), output.getType()
        ports = {port.getName(): port for port in declaration.getActiveInputs()}
        implementation = declaration.getImplementation()

        def expanded(graph: NodeGraph, /) -> _Value:
            resolve = graph_values(graph, translated, authored_value, interface=lambda key: operand(ports[key]))
            return resolve(selected_output(graph, output.getName()))

        if declaration.getDocument() != library and isinstance(implementation, NodeGraph):
            return expanded(implementation)
        inputs = {key: operand(port) for key, port in ports.items()}
        kinds = {key: port.getType() for key, port in ports.items()}
        prim = shader.GetPrim() if shader else None
        native = prim is not None and blender_layer(authored_layer(attr))

        def metadata(key: str, /) -> object:
            return prim.GetCustomDataByKey(f"blender:{key}") if prim is not None else None

        if name == "normalmap":
            explicit = metadata("normalChart")
            infer = native and any(inputs[axis].term is None for axis in _AXES[:2])
            frames = (explicit,) if isinstance(explicit, str) else tuple(inputs["in"].samples) if infer else ()
            match frames:
                case () | (str(),):
                    base = metadata("normalBase")
                    return _normal(
                        inputs,
                        _width(kinds["scale"]),
                        next(iter(frames), ""),
                        base=base if base in {"ORIGINAL", "DISPLACED"} else None,
                        invert=metadata("bumpInvert"),
                        filter_width=metadata("bumpFilterWidth"),
                    )
                case _:
                    raise GraphError("normal texture requires one identifiable UV chart", frames)
        values = {key: value.term for key, value in inputs.items()}
        stage = prim.GetStage() if prim is not None else None

        def length(key: str, target: float, default: str = "", /) -> Term:
            held = inputs[key]
            port = shader.GetInput(key) if shader else None
            consumer = port.GetAttr().GetCustomDataByKey("unit") if port else None
            producer = usd.Attribute.GetCustomDataByKey(held.origin, "unit") if held.origin is not None else None
            unit = consumer or producer or held.unit
            inherited = native and default == "centimeter" and not unit
            scale = geom.GetStageMetersPerUnit(stage) if inherited else units[unit or default] if unit or default else target
            match kinds[key], scale / target:
                case _, 1.0:
                    return held.term
                case "vector3", factor:
                    return vector("SCALE", held.term, factor)
                case _, factor:
                    return product(held.term, factor)

        match name:
            case "image":
                authored = source(shader.GetInput("sourceColorSpace")) if shader else None
                encoding = usd.Attribute.Get(authored) if authored is not None else ""
                if not isinstance(encoding, str):
                    raise GraphError("invalid MaterialX image color space", encoding)
                return image(kind, inputs, encoding)
            case _ if name == SURFACE:
                return _Value(
                    bsdf(
                        {
                            sockets[key]: length(key, units["micron"] if unit == "micron" else scene_scale, unit) if (unit := _DISTANCES.get(key)) else term
                            for key, term in values.items()
                            if term is not None
                        },
                        kind=shader_kind,
                    )
                )
            case "displacement":
                target = geom.GetStageMetersPerUnit(stage) if stage is not None else scene_scale
                height = length("displacement", target)
                scale = length("scale", target)
                if _width(kinds["displacement"]) == 1:
                    return _Value(displacement(height, scale=scale))
                return _Value(Expr.of(bpy.types.ShaderNodeVectorDisplacement, height, 0.0, scale, socket_type=bpy.types.NodeSocketVector, members={"space": "TANGENT"}))
            case "geompropvalue" if kind == "vector2" and isinstance(key := values["geomprop"], str) and stage is not None and key in charts(stage) and values["default"] == (0.0, 0.0, 0.0):
                return _Value(uv_frame(key)[0], coordinates=frozenset((key,)))
            case "heighttonormal" if inputs["texcoord"].coordinates == frozenset(("",)):
                return _Value(_Height(values["in"], values["scale"]))
            case "conductor_bsdf" if values["distribution"] == "ggx" and not values["retroreflective"]:
                x, y = (inputs["roughness"].channel(index) for index in range(2))
                narrow, wide = (min(x, y), max(x, y)) if isinstance(x, float) and isinstance(y, float) else (math("MINIMUM", x, y), math("MAXIMUM", x, y))
                ratio = 1.0 if wide == 0.0 else narrow / wide if isinstance(wide, float) else math("DIVIDE", narrow, wide)
                roughness = (wide * narrow) ** 0.25
                anisotropy = unit_factor((1.0 - ratio) / 0.9)
                normal, tangent = values["normal"], values["tangent"]
                basis = tangent if tangent is not None else _frame("tangent")
                turned = vector("CROSS_PRODUCT", normal if normal is not None else _frame("normal"), basis)
                oriented = (
                    (turned if y > x else basis) if isinstance(x, float) and isinstance(y, float) else typed_mix(bpy.types.NodeSocketVector, math("GREATER_THAN", y, x), basis, turned, blend="MIX")
                )
                conductor = conductor_bsdf(
                    broadcast_term(values["ior"], bpy.types.NodeSocketVector),
                    broadcast_term(values["extinction"], bpy.types.NodeSocketVector),
                    roughness=roughness,
                    anisotropy=anisotropy,
                    normal=normal,
                    tangent=oriented,
                    film_nm=(length("thinfilm_thickness", units["nanometer"], "nanometer"), values["thinfilm_ior"], None),
                )
                distribution = metadata("conductorDistribution")
                held = replace(conductor, members=conductor.members | {"distribution": distribution}) if distribution in {"GGX", "MULTI_GGX", "BECKMANN"} else conductor
                weight = values["weight"]
                return _Value(held if weight == 1.0 else _mix(weight, None, held))
            case "surface":
                emission = Expr.of(bpy.types.ShaderNodeEmission, values["edf"], 1.0, socket_type=bpy.types.NodeSocketShader) if values["edf"] is not None else None
                shading = _add_shader(values["bsdf"], emission)
                opacity = values["opacity"]
                transparent = Expr.of(bpy.types.ShaderNodeBsdfTransparent, socket_type=bpy.types.NodeSocketShader)
                return _Value(shading if opacity == 1.0 else _mix(opacity, transparent, shading))
            case "uniform_edf":
                return inputs["color"]
            case "absorption_vdf" | "anisotropic_vdf":
                zero = (0.0, 0.0, 0.0)
                return _Value(
                    Expr(
                        kind=bpy.types.ShaderNodeVolumeCoefficients,
                        socket="Volume",
                        socket_type=bpy.types.NodeSocketShader,
                        inputs=(("Absorption Coefficients", values["absorption"]), ("Scatter Coefficients", values.get("scattering", zero)), ("Anisotropy", values.get("anisotropy", 0.0))),
                    )
                )
            case "volume":
                volume, emission = values["vdf"], values["edf"]
                if emission is None:
                    return _Value(volume)
                black = (0.0, 0.0, 0.0)
                glowing = Expr(
                    kind=bpy.types.ShaderNodeVolumeCoefficients,
                    socket="Volume",
                    socket_type=bpy.types.NodeSocketShader,
                    inputs=(("Absorption Coefficients", black), ("Scatter Coefficients", black), ("Emission Coefficients", emission)),
                )
                return _Value(_add_shader(volume, glowing))
            case "mix" if kind in {"BSDF", "VDF", "surfaceshader", "volumeshader"}:
                return _Value(_mix(values["mix"], values["bg"], values["fg"]))
            case "add" if kind in {"BSDF", "VDF"}:
                return _Value(_add_shader(*values.values()))
            case _:
                pass

        try:
            return _native(name, output.getName(), kind, inputs, {key: _width(port_kind) for key, port_kind in kinds.items()})
        except GraphError:
            if not isinstance(implementation, NodeGraph):
                raise
        return expanded(implementation)

    def usd_graph() -> Callable[[object], _Value]:
        @cache
        def bound(attr: object, /) -> tuple[object, "NodeDef", "Output", tuple[tuple[Input, object | None], ...]]:
            shader = shade.Shader(usd.Attribute.GetPrim(attr))
            asset = shader.GetSourceAsset(CONTEXT)
            definition = shader_definition(registry, shader)
            identifier = shader.GetSourceAssetSubIdentifier(CONTEXT) if asset else definition.GetIdentifier() if definition else shader.GetIdAttr().Get()
            library_scope = document(asset.resolvedPath) if asset and asset.resolvedPath else library
            schema = library_scope.getNodeDef(identifier) if identifier else None
            if schema is None or (asset and not asset.resolvedPath):
                raise GraphError(usd.Attribute.GetPath(attr), "unresolved MaterialX definition", identifier, asset)
            name = shade.Output(attr).GetBaseName()
            selected = schema.getActiveOutput(name)
            if selected is None:
                terminal_kind = {shade.Tokens.surface: SURFACE_SHADER_TYPE_STRING, shade.Tokens.displacement: DISPLACEMENT_SHADER_TYPE_STRING, shade.Tokens.volume: VOLUME_SHADER_TYPE_STRING}.get(name)
                match tuple(output for output in schema.getActiveOutputs() if output.getType() == terminal_kind):
                    case (output,):
                        selected = output
                    case _:
                        raise GraphError(usd.Attribute.GetPath(attr), "missing MaterialX output", name)
            independent = schema.getNodeString() == "normalmap" and isinstance(shader.GetPrim().GetCustomDataByKey("blender:normalChart"), str)
            return shader, schema, selected, tuple((port, None if independent and port.getName() in _AXES[:2] else source(shader.GetInput(port.getName()))) for port in schema.getActiveInputs())

        def dependencies(attr: object, /) -> tuple[object, ...]:
            return tuple(origin for _, origin in bound(attr)[3] if origin is not None and shade.Output(origin))

        @cache
        def resolved(attr: object, /) -> _Value:
            shader, schema, output, ports = bound(attr)
            origins = {port.getName(): origin for port, origin in ports}

            def operand(port: Input, /) -> _Value:
                origin = origins[port.getName()]
                if origin is None:
                    return literal(port.getValue(), port.getType(), item=port, geomprop=port.getDefaultGeomPropString())
                if shade.Output(origin):
                    held = resolved(origin)
                    return replace(held, origin=held.origin or origin)
                return literal(usd.Attribute.Get(origin), port.getType(), origin)

            try:
                return translated(schema, output, operand, attr=attr, shader=shader)
            except (GraphError, KeyError) as cause:
                raise GraphError(usd.Attribute.GetPath(attr), *cause.args) from cause

        def resolve(root: object, /) -> _Value:
            try:
                seq.iter(resolved)(TopologicalSorter({attr: dependencies(attr) for attr in reached((root,), dependencies)}).static_order())
            except CycleError as cause:
                raise GraphError("cyclic MaterialX graph", tuple(map(usd.Attribute.GetPath, cause.args[1]))) from cause
            return resolved(root)

        return resolve

    def plan(path: str, read: Callable[[str], _Value | None], /, *, method: object = None) -> Outcome[_Material]:
        def terminal(name: str, socket: type[bpy.types.NodeSocket], /) -> Outcome[Expr | None]:
            try:
                value = read(name)
                match value.term if value is not None else None:
                    case None:
                        return Ok(None)
                    case Expr(socket_type=shape) as term if shape is socket:
                        return Ok(term)
                    case _:
                        raise GraphError("incompatible Blender terminal", name)
            except (ValueError, KeyError, RuntimeError, TypeError) as cause:
                return Error(Fault.of(Reason.OUTSIDE, path, cause, member=name))

        results = tuple(starmap(terminal, (("surface", bpy.types.NodeSocketShader), ("displacement", bpy.types.NodeSocketVector), ("volume", bpy.types.NodeSocketShader))))
        shading, offset, volume = (result.ok if isinstance(result, Ok) else None for result in results)
        faults = tuple(fault for result in results if isinstance(result, Error) for fault in result.error)
        report = (faults[0], *faults[1:]) if faults else None
        mode: Literal["BUMP", "DISPLACEMENT", "BOTH"] | None
        match method, offset:
            case _, None:
                mode = None
            case "BUMP" | "BOTH" | "DISPLACEMENT", _:
                mode = method
            case _:
                mode = "DISPLACEMENT"
        return Error(report or Fault.of(Reason.ABSENT, path, member="MaterialX terminal")) if shading is offset is volume is None else Ok(_Material(shading, offset, volume, mode, report))

    resolve = usd_graph()

    @cache
    def planned(material: object, /) -> Outcome[_Material]:
        reference = shade.Material.GetPrim(material)
        getter = {"surface": material.GetSurfaceOutput, "volume": material.GetVolumeOutput, "displacement": material.GetDisplacementOutput}

        def read(name: str, /) -> _Value | None:
            root = _terminal(getter[name](CONTEXT))
            return resolve(root) if root is not None else None

        return plan(str(reference.GetPath()), read, method=reference.GetCustomDataByKey("blender:displacementMethod"))

    def standalone(material: Node, /) -> Outcome[_Material]:
        resolve_mx = graph_values(material.getDocument(), translated, authored_value)
        return plan(material.getNamePath(), lambda name: resolve_mx(port) if (port := material.getActiveInput(f"{name}shader")) is not None else None)

    return planned, standalone


def _installed(material: bpy.types.Material, plan: _Material, identity: Identity, /) -> Outcome[bpy.types.Material]:
    def install(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.Material]:
        before = frozenset(tree.nodes)
        if any(isinstance(node, bpy.types.ShaderNodeOutputMaterial) and node.inputs is not None and any(socket.is_linked for socket in node.inputs) for node in before):
            return Error(Fault.of(Reason.OUTSIDE, material, "a connected material output", member="an unbound material output"))
        with ExitStack() as changes:
            changes.callback(lambda: seq.iter(tree.nodes.remove)(tuple(node for node in tree.nodes if node not in before)))
            result = surface(material, plan.surface, identity, displacement=plan.displacement, volume=plan.volume, method=plan.method, scope=Some(changes))
            return retained(result.bind(lambda held: Ok(held) if before else arrange_tree(tree, identity).map(lambda _: held)), changes)

    return tree_of(material).bind(install)


def imported(path: Path, identity: Identity, /, *, material_path: str | None = None) -> Outcome[bpy.types.Material]:
    """Installs a standalone MaterialX material in an editable Blender node tree."""

    def selected() -> tuple[Node, ...]:
        document = materialx_document(str(path.resolve()))
        return tuple(
            material for material in document.getMaterialNodes() if material_path is None or material_path.lstrip("/") in {material.getNamePath(), f"MaterialX/Materials/{material.getName()}"}
        )

    def bind(plan: _Material, material: Node, /) -> Outcome[bpy.types.Material]:
        if plan.faults:
            return Error(plan.faults)
        return kept_block(attempt(path, bpy.data.materials.new, material.getName()), lambda held: emptied(held).bind(lambda _: _installed(held, plan, identity)))

    def install(materials: tuple[Node, ...], /) -> Outcome[bpy.types.Material]:
        match materials:
            case (material,):
                _, standalone = _planner(copy_textures=False)
                return standalone(material).bind(lambda plan: bind(plan, material))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, path, tuple(material.getNamePath() for material in materials), member=material_path or "one MaterialX material"))

    return attempt(path, selected).bind(install)


def import_hook(identity: Identity, /, *, copy_textures: bool, report: Callable[[str, Faults | None], None]) -> type[bpy.types.USDHook]:
    """Builds a USD hook that installs editable MaterialX shaders."""
    planned, _ = _planner(copy_textures=copy_textures)
    installed: dict[object, Outcome[_Material]] = {}

    def poll(_context: _MaterialImportContext, material: object, /) -> bool:
        match planned(material):
            case Ok(plan):
                return plan.surface is not None or not shade.Material.ComputeSurfaceSource(material)[0]
            case _:
                return False

    def install(context: _MaterialImportContext, material: bpy.types.Material, source: object, /) -> bool:
        token = _LOCALIZE.set(cache(context.import_texture))
        try:
            result = planned(source).bind(lambda plan: _installed(material, plan, identity).map(lambda _: plan))
            installed[shade.Material.GetPath(source)] = result
            return result.is_ok()
        finally:
            _LOCALIZE.reset(token)

    def completed(context: _SceneImportContext, /) -> bool:
        stage = context.get_stage()
        imported = {path for path, ids in context.get_prim_map().items() if any(isinstance(held, bpy.types.Material) for held in ids)}

        def result(path: object, /) -> Faults | None:
            match installed.get(path):
                case Ok(plan):
                    return plan.faults
                case Error(faults):
                    return faults
                case _:
                    match planned(shade.Material(usd.Stage.GetPrimAtPath(stage, path))):
                        case Error(faults):
                            return faults
                        case Ok(plan) if plan.faults:
                            return plan.faults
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
