"""Carry Blender's color spaces, UV charts, normal maps and length units onto MaterialX shaders."""

from collections.abc import Callable, Mapping
from functools import cache
from pathlib import PurePosixPath

import bpy
import PyOpenColorIO

from rasm.materials.exchange.bindings import COLORS, gf, sdf, sdr, shade, TYPES, usd
from rasm.materials.exchange.exports.fields import AFFINE_OPERATIONS
from rasm.materials.exchange.exports.networks import connect, ShaderNetwork
from rasm.materials.exchange.exports.sources import MaterialExport, socket_inputs
from rasm.materials.exchange.usd_shaders import input_value, shader_output, value_producer
from rasm.nodes.trees.traversal import SocketOccurrence
from rasm.textures.errors import MaterialXError

# --- [OPERATIONS] ---------------------------------------------------------------------------


# --- [TEXTURES]


def resolve_textures(owner: object, spaces: Mapping[PurePosixPath, str], charts: Mapping[str, str], /) -> None:
    """Tags each texture file beneath a prim with its color space and names each UV chart by its primvar."""
    for shader in (shade.Shader(prim) for prim in usd.PrimRange(owner) if prim.IsA(shade.Shader)):
        file = value_producer(shader.GetInput("file"))
        asset = usd.Attribute.Get(file) if file is not None else None
        if isinstance(asset, sdf.AssetPath) and (space := spaces.get(PurePosixPath(asset.path))) is not None:
            colored = any(output.GetTypeName() in COLORS for output in shader.GetOutputs()[:1])
            usd.Attribute.SetColorSpace(file, space if colored else PyOpenColorIO.ROLE_DATA)
        if shader.GetIdAttr().Get() == "ND_geompropvalue_vector2":
            chart = shader.GetInput("geomprop")
            current = chart.Get()
            if (name := charts.get(current, current)) != current:
                chart.Set(name)


# --- [INPUTS]


def transform_input(network: ShaderNetwork, shader: object, definition: object, name: str, operation: str, operand: float | tuple[float, ...], /) -> None:
    """Applies an arithmetic operation to an input, through a node where it is connected and to its value otherwise."""
    value, attr = input_value(shader, definition, name)
    port = shade.Shader.GetInput(shader, name)
    kind, right = ("vector3", gf.Vec3f(*operand)) if isinstance(operand, tuple) else ("float", operand)
    if attr is not None and shade.Output(attr):
        siblings = ShaderNetwork(network.registry, shade.Shader.GetPrim(shader).GetParent())
        connect(port, siblings.materialx(f"ND_{operation}_{kind}", shade.Output(attr), right))
    else:
        result = AFFINE_OPERATIONS[operation](value, operand)
        port.Set(gf.Vec3f(*result) if isinstance(operand, tuple) else float(result))


def scale_lengths(network: ShaderNetwork, shader: object, definition: object, meters_per_unit: float, /) -> None:
    """Restates the authored lengths of an OpenPBR shader in centimeters."""
    for name in ("transmission_depth", "subsurface_radius"):
        if port := shade.Shader.GetInput(shader, name):
            transform_input(network, shader, definition, name, "multiply", meters_per_unit * 100.0)
            port.GetAttr().SetCustomDataByKey("unit", "centimeter")


# --- [NORMALS]


def author_tangent_frame(network: ShaderNetwork, shader: object, names: tuple[str, str], /) -> None:
    """Connects a normal map to the world-space tangent frame held by two primvars, keeping its handedness."""
    tangent, bitangent = (
        network.materialx("ND_transformvector_vector3", **{"in": network.materialx("ND_geompropvalue_vector3", geomprop=name), "fromspace": "object", "tospace": "world"}) for name in names
    )
    unit = network.materialx("ND_normalize_vector3", tangent)
    cross = network.materialx("ND_crossproduct_vector3", network.materialx("ND_normal_vector3", space="world"), unit)
    sign = network.materialx("ND_sign_float", network.materialx("ND_dotproduct_vector3", cross, bitangent))
    connect(shade.Shader.CreateInput(shader, "tangent", TYPES.Float3), unit)
    connect(shade.Shader.CreateInput(shader, "bitangent", TYPES.Float3), network.materialx("ND_multiply_vector3FA", cross, sign))


def normal_recorder(export: MaterialExport, /) -> Callable[[object, object, Mapping[str, SocketOccurrence]], None]:
    """Returns a function recording the Blender nodes behind a shader's linked inputs.

    The function takes a shader, its definition and the node output linked to each input. It completes a normal map or bump
    two shaders share once, and refuses an input the shader holds no connection for.
    """
    network, sockets, charts = export.network, export.source.sockets, export.meshes.charts

    @cache
    def normal(attr: object, occurrence: SocketOccurrence, /) -> None:
        shader, definition, _ = shader_output(network.registry, attr)
        prim, mapped = shade.Shader.GetPrim(shader), sdr.ShaderNode.GetFunction(definition) == "normalmap"
        match occurrence.node:
            case bpy.types.ShaderNodeBump(invert=inverted) if mapped:
                ports = socket_inputs(occurrence)
                (width,) = sockets.outputs(ports["Filter Width"]) or (ports["Filter Width"],)
                if isinstance(width.socket, bpy.types.NodeSocketFloatPixel | bpy.types.NodeSocketFloat) and (not width.socket.is_output or isinstance(width.node, bpy.types.ShaderNodeValue)):
                    prim.SetCustomDataByKey("blender:bumpFilterWidth", width.socket.default_value)
                prim.SetCustomDataByKey("blender:bumpInvert", inverted)
                _, inner = input_value(shader, definition, "normal")
                for parent in sockets.outputs(ports["Normal"]) if inner is not None and shade.Output(inner) else ():
                    normal(inner, parent)
            case bpy.types.ShaderNodeNormalMap(space=space, uv_map=uv_map, base=base, convention=convention):
                chart = charts.names.get(uv_map, "") if uv_map else charts.primary
                if not mapped or space != "TANGENT" or not chart:
                    raise MaterialXError(shade.Shader.GetPath(shader), "unsupported normal basis", space, uv_map)
                prim.SetCustomDataByKey("blender:normalChart", chart)
                prim.SetCustomDataByKey("blender:normalBase", base)
                if chart != charts.primary:
                    author_tangent_frame(ShaderNetwork(network.registry, prim.GetParent()), shader, export.meshes.tangent_frame(chart))
                if convention == "DIRECTX":
                    transform_input(network, shader, definition, "in", "add", (0.0, 1.0, 0.0))
            case _:
                pass

    def record(shader: object, definition: object, linked: Mapping[str, SocketOccurrence], /) -> None:
        for name, occurrence in linked.items():
            _, attr = input_value(shader, definition, name)
            match occurrence.node:
                case bpy.types.ShaderNodeBump() | bpy.types.ShaderNodeNormalMap() if attr is not None and shade.Output(attr):
                    normal(attr, occurrence)
                case node if (attr is None or not shade.Output(attr)) and not isinstance(node, bpy.types.ShaderNodeRGB | bpy.types.ShaderNodeValue):
                    raise MaterialXError(shade.Shader.GetPath(shader), name, "native MaterialX omitted a linked value", node.bl_idname)
                case _:
                    pass

    return record


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["normal_recorder", "resolve_textures", "scale_lengths"]
