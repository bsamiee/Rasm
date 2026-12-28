"""Author Blender shader inputs as MaterialX constants and nodes."""

from collections.abc import Callable, Mapping
from functools import cache, partial
from math import degrees
from pathlib import PurePosixPath
from types import MappingProxyType
from typing import Final

import bpy
import numpy
import PyOpenColorIO
from rasm.nodes.expressions.values import ROTATION_AXES

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.materials.interchange.arithmetic import SCALAR_OPERATIONS, VECTOR_OPERATIONS
from rasm.materials.interchange.bindings import gf, sdf, shade
from rasm.materials.interchange.exports.conventions import normal_recorder, world_direction
from rasm.materials.interchange.exports.fields import FIELD_OPERATIONS, float_values
from rasm.materials.interchange.exports.networks import ShaderNetwork
from rasm.materials.interchange.exports.sources import MaterialExport, socket_inputs
from rasm.materials.texture_maps.sampling import MATERIALX_ADDRESS
from rasm.nodes.trees.traversal import SocketOccurrence
from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.documents import data_library
from rasm.textures.materialx.graph import component_count, unwrap

# --- [VALUES] ---------------------------------------------------------------------------

MATH_OPERATIONS: Final[Mapping[str, str]] = MappingProxyType({mode: name for modes in (SCALAR_OPERATIONS, VECTOR_OPERATIONS) for name, mode in modes.items()})

# --- [OPERATIONS] -----------------------------------------------------------------------


def scalar_operation(network: ShaderNetwork, operation: str, /, *operands: object) -> object:
    """Applies a MaterialX scalar operation, folding constants in place of authoring a node."""
    constants = tuple(value for value in operands if isinstance(value, float))
    if len(constants) == len(operands) and (calculate := FIELD_OPERATIONS.get(operation)) is not None:
        return calculate(*constants)
    return network.materialx(f"ND_{operation}_float", *operands)


def operand_author(export: MaterialExport, /) -> Callable[[SocketOccurrence, str], object]:
    """Returns a function authoring the value behind a Blender shader input once per MaterialX type.

    The function takes an input and a MaterialX type, and returns a USD constant or the output of the node it authored.
    """
    network, source, sockets, charts = export.network, export.source, export.source.sockets, export.meshes.charts
    scalar = partial(scalar_operation, network)
    recorded = normal_recorder(export, native=False)

    @cache
    def coordinates(state: SocketOccurrence, /) -> object:
        (held,) = sockets.providers(state)
        match held.node:
            case bpy.types.ShaderNodeMapping(vector_type="POINT" | "VECTOR" | "TEXTURE") as mapping:
                ports = socket_inputs(held)
                rotation, scale = (operand(ports[name], "vector3") for name in ("Rotation", "Scale"))
                location = operand(ports["Location"], "vector3") if "Location" in ports else gf.Vec3f(0.0)
                return placed_coordinates(network, mapping, coordinates(ports["Vector"]), rotation, scale, location)
            case bpy.types.ShaderNodeUVMap(uv_map=chart) if chart:
                name = charts.names.get(chart, "")
            case bpy.types.ShaderNodeUVMap() | bpy.types.ShaderNodeTexCoord() if held.socket.identifier == "UV":
                name = charts.primary
            case _ if not held.socket.is_output:
                name = charts.primary
            case _:
                raise MaterialXError(held.node.name, held.socket.identifier, "unsupported texture chart")
        if not name:
            raise MaterialXError(held.node.name, "unresolved texture chart")
        return network.materialx("ND_geompropvalue_vector2", geomprop=name)

    @cache
    def image(node: bpy.types.ShaderNodeTexImage, coordinate: SocketOccurrence, /) -> object:
        asset = source.assets.get(node.image) if node.image is not None else None
        if node.projection != "FLAT" or asset is None:
            raise MaterialXError(node.name, "unsupported image mapping")
        address = MATERIALX_ADDRESS[node.extension]
        interpolation = "cubic" if node.interpolation == "Smart" else node.interpolation.lower()
        texture = network.materialx("ND_image_color4", file=sdf.AssetPath(asset), texcoord=coordinates(coordinate), uaddressmode=address, vaddressmode=address, filtertype=interpolation)
        if space := source.spaces.get(PurePosixPath(asset), ""):
            shade.Shader(shade.Output.GetPrim(texture)).GetInput("file").GetAttr().SetColorSpace(space)
        return texture

    @cache
    def operand(state: SocketOccurrence, kind: str, /) -> object:
        (held,) = sockets.providers(state)
        socket, ports = held.socket, socket_inputs(held)

        def read(name: str, shape: str, /) -> object:
            return operand(ports[name], shape)

        match held.node:
            case node if not socket.is_output or isinstance(node, bpy.types.ShaderNodeRGB | bpy.types.ShaderNodeValue):
                default = Descriptor.resolve(socket, ("default_value",), bpy.types.Property).map(lambda found: found.read(socket))
                return constant_operand(unwrap(node.name, default), kind)
            case bpy.types.ShaderNodeTexImage() as node:
                return image_operand(network, image(node, ports["Vector"]), kind, alpha=socket.identifier == "Alpha")
            case bpy.types.ShaderNodeSeparateColor(mode="RGB"):
                return network.materialx("ND_extract_color3", read("Color", "color3"), ("Red", "Green", "Blue").index(socket.identifier))
            case bpy.types.ShaderNodeSeparateXYZ():
                return network.materialx("ND_extract_vector3", read("Vector", "vector3"), "XYZ".index(socket.identifier))
            case bpy.types.ShaderNodeCombineColor(mode="RGB") | bpy.types.ShaderNodeCombineXYZ():
                return network.materialx(f"ND_combine3_{kind}", *(operand(port, "float") for port in held.inputs()[:3]))
            case bpy.types.ShaderNodeMath(operation=mode, use_clamp=clamped) if kind == "float":
                terms = tuple(operand(port, "float") for port in held.inputs())
                match mode, terms:
                    case "MULTIPLY_ADD", (a, b, c):
                        result = scalar("add", scalar("multiply", a, b), c)
                    case ("GREATER_THAN", (a, b)) | ("LESS_THAN", (b, a)):
                        return network.materialx("ND_ifgreater_float", a, b, 1.0, 0.0)
                    case _ if data_library().getNodeDef(f"ND_{(name := MATH_OPERATIONS.get(mode, mode.lower()))}_float") is not None:
                        result = scalar(name, *terms)
                    case _:
                        raise MaterialXError(held.node.name, mode, "unsupported scalar operation")
                return scalar("clamp", result, 0.0, 1.0) if clamped else result
            case bpy.types.ShaderNodeClamp(clamp_type="MINMAX") if kind == "float":
                return scalar("clamp", *(operand(port, "float") for port in held.inputs()))
            case bpy.types.ShaderNodeVectorMath(operation="MULTIPLY_ADD"):
                a, b, c = (operand(port, "vector3") for port in held.inputs())
                return network.materialx("ND_add_vector3", network.materialx("ND_multiply_vector3", a, b), c)
            case bpy.types.ShaderNodeVectorMath(operation="SCALE"):
                return network.materialx("ND_multiply_vector3FA", read("Vector", "vector3"), read("Scale", "float"))
            case bpy.types.ShaderNodeVectorMath(operation=mode) if (name := MATH_OPERATIONS.get(mode)) is not None:
                return network.materialx(f"ND_{name}_vector3", *(operand(port, "vector3") for port in held.inputs()))
            case bpy.types.ShaderNodeVectorRotate(rotation_type=mode, invert=inverted) if mode != "EULER_XYZ":
                axis = read("Axis", "vector3") if mode == "AXIS_ANGLE" else next(gf.Vec3f(*value) for value, turn in ROTATION_AXES.items() if turn == mode and isinstance(value, tuple))
                amount = scalar("multiply", read("Angle", "float"), degrees(1.0 if inverted else -1.0))
                value, center = (read(name, "vector3") for name in ("Vector", "Center"))
                if center == gf.Vec3f(0.0):
                    return network.materialx("ND_rotate3d_vector3", value, amount, axis)
                offset = network.materialx("ND_subtract_vector3", value, center)
                return network.materialx("ND_add_vector3", network.materialx("ND_rotate3d_vector3", offset, amount, axis), center)
            case bpy.types.ShaderNodeMix(blend_type="MIX", data_type=shape, factor_mode=mode, clamp_factor=clamp, clamp_result=clipped) if shape != "ROTATION":
                factor, back, front = held.inputs()
                weight = "vector3" if shape == "VECTOR" and mode == "NON_UNIFORM" else "float"
                gain = operand(factor, weight)
                if clamp:
                    gain = scalar("clamp", gain, 0.0, 1.0) if weight == "float" else network.materialx("ND_clamp_vector3FA", gain, 0.0, 1.0)
                operation = f"ND_mix_{kind}" if weight == "float" else f"ND_mix_{kind}_{weight}"
                mixed = network.materialx(operation, operand(front, kind), operand(back, kind), gain)
                return network.materialx(f"ND_clamp_{kind}FA", mixed, 0.0, 1.0) if shape == "RGBA" and clipped else mixed
            case bpy.types.ShaderNodeAttribute(attribute_type="GEOMETRY", attribute_name=name):
                if socket.identifier == "Alpha":
                    return network.materialx("ND_extract_color4", network.materialx("ND_geompropvalue_color4", geomprop=name), 3)
                return network.materialx(f"ND_geompropvalue_{kind}", geomprop=name)
            case bpy.types.ShaderNodeNormalMap(space="TANGENT", convention=convention) if kind == "vector3":
                color = read("Color", "vector3")
                encoded = network.materialx("ND_add_vector3", network.materialx("ND_multiply_vector3", color, gf.Vec3f(1.0, -1.0, 1.0)), gf.Vec3f(0.0, 1.0, 0.0)) if convention == "DIRECTX" else color
                return recorded(network.materialx("ND_normalmap_float", **{"in": encoded, "scale": read("Strength", "float")}), held)
            case bpy.types.ShaderNodeBump(invert=inverted) if kind == "vector3":
                height = network.materialx("ND_heighttonormal_vector3", **{"in": read("Height", "float"), "scale": read("Strength", "float")})
                distance = read("Distance", "float")
                scale = scalar_operation(network, "multiply", distance, -1.0) if inverted else distance
                normal = {"normal": read("Normal", "vector3")} if sockets.outputs(ports["Normal"]) else {}
                return recorded(network.materialx("ND_normalmap_float", **{"in": height, "scale": scale, **normal}), held)
            case bpy.types.ShaderNodeTangent(direction_type="UV_MAP", uv_map=chart) if kind == "vector3":
                if not chart or charts.names.get(chart) == charts.primary:
                    return network.materialx("ND_tangent_vector3", space="world")
                name, _ = export.meshes.tangent_frame(charts.names[chart])
                tangent = network.materialx("ND_normalize_vector3", world_direction(network, name))
                shade.Output.GetPrim(tangent).SetCustomDataByKey("blender:tangentChart", charts.names[chart])
                return tangent
            case bpy.types.ShaderNodeNewGeometry() if socket.identifier in {"Normal", "Position"}:
                return network.materialx(f"ND_{socket.identifier.lower()}_vector3", space="world")
            case node:
                raise MaterialXError(node.name, socket.identifier, kind, "unsupported Blender material operand")

    return operand


def placed_coordinates(network: ShaderNetwork, mapping: bpy.types.ShaderNodeMapping, texcoord: object, rotation: object, scale: object, location: object, /) -> object:
    """Authors a planar Mapping node as a MaterialX texture placement, which states the inverse of a point mapping."""
    if not all(isinstance(value, gf.Vec3f) for value in (rotation, scale, location)) or any(float_values(rotation)[:2]):
        raise MaterialXError(mapping.name, "nonconstant or nonplanar texture transform")
    inverse = mapping.vector_type == "TEXTURE"
    size, offset = (numpy.asarray(value)[:2] for value in (scale, location))
    return network.materialx(
        "ND_place2d_vector2",
        texcoord=texcoord,
        operationorder=int(inverse),
        rotate=degrees(float_values(rotation)[2]) * (1.0 if inverse else -1.0),
        scale=gf.Vec2f(*float_values(size if inverse else 1.0 / size)),
        offset=gf.Vec2f(*float_values(offset if inverse else -offset)),
    )


def constant_operand(value: object, kind: str, /) -> object:
    """Converts a socket's default value to a MaterialX type, a color reading as its luminance in a scalar one."""
    match kind, value:
        case "boolean", _:
            return bool(value)
        case "float", int() | float():
            return float(value)
        case "float", _:
            return float(numpy.dot(float_values(value)[:3], PyOpenColorIO.GetCurrentConfig().getDefaultLumaCoefs()))
        case _:
            width = component_count(kind)
            components = (float(value),) * width if isinstance(value, int | float) else float_values(value)[:width]
            return (gf.Vec2f, gf.Vec3f, gf.Vec4f)[width - 2](*components)


def image_operand(network: ShaderNetwork, texture: object, kind: str, /, *, alpha: bool) -> object:
    """Reads the alpha of a four-channel image node, or its color in a MaterialX type, a scalar one taking its luminance."""
    match kind:
        case _ if alpha:
            return network.materialx("ND_extract_color4", texture, 3)
        case "float":
            luminance = gf.Vec3f(*PyOpenColorIO.GetCurrentConfig().getDefaultLumaCoefs())
            return network.materialx("ND_dotproduct_vector3", network.materialx("ND_convert_color4_vector3", texture), luminance)
        case "color4":
            return texture
        case _:
            return network.materialx(f"ND_convert_color4_{kind}", texture)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
