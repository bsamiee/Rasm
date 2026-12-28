"""Author Blender closures and displacement as MaterialX shaders."""

from collections.abc import Callable
from functools import cache, partial

import bpy
import PyOpenColorIO

from rasm.materials.interchange.bindings import CONTEXT, geom, gf, shade, usd
from rasm.materials.interchange.exports.conventions import normal_recorder, scale_lengths
from rasm.materials.interchange.exports.fields import Field
from rasm.materials.interchange.exports.networks import connect, library_node
from rasm.materials.interchange.exports.operands import scalar_operation
from rasm.materials.interchange.exports.preview_surface import area_mix, conductor_preview, open_pbr_preview, PreviewFields
from rasm.materials.interchange.exports.sampling import operand_field
from rasm.materials.interchange.exports.sources import MaterialExport, socket_inputs
from rasm.materials.interchange.usd_shaders import input_value
from rasm.nodes.trees.traversal import SocketOccurrence
from rasm.textures.errors import MaterialXError

# --- [OPERATIONS] -----------------------------------------------------------------------


def closure_author(
    export: MaterialExport, operand: Callable[[SocketOccurrence, str], object], sample: Callable[[object], Field], /, *, universal: bool
) -> Callable[[SocketOccurrence], tuple[object, PreviewFields]]:
    """Returns a function authoring each Blender closure once as a MaterialX surface shader.

    The function returns the shader's output and the Preview Surface inputs standing for the closure.

    Args:
        export: Material whose prim holds the shaders.
        operand: Authors a shader input in a MaterialX type.
        sample: Evaluates a connected shader output.
        universal: Whether to derive Preview Surface inputs, which stay empty otherwise.
    """
    network, sockets = export.network, export.source.sockets
    native, _, _ = shade.Material(network.owner).ComputeSurfaceSource(CONTEXT)
    scalar, read = partial(scalar_operation, network), partial(operand_field, sample)
    recorded = normal_recorder(export, native=True)

    def open_pbr(occurrence: SocketOccurrence, /) -> tuple[object, PreviewFields]:
        identifier = "ND_open_pbr_surface_surfaceshader"
        definition = network.definition(identifier)
        ports = {name.lower().replace(" ", "_"): port for name, port in socket_inputs(occurrence).items()}
        linked = {name: held for name, port in ports.items() if name != "weight" for held in sockets.outputs(port)}
        if occurrence == export.source.terminals.get("Surface") and native and native.GetIdAttr().Get() == identifier:
            shader, output = native, network.output(native)
            for name, provider in linked.items():
                _, attr = input_value(shader, definition, name)
                connected = attr is not None and shade.Output(attr)
                if not connected and not isinstance(provider.node, bpy.types.ShaderNodeRGB | bpy.types.ShaderNodeValue):
                    raise MaterialXError(shade.Shader.GetPath(shader), name, "native MaterialX omitted a linked value", provider.node.bl_idname)
                if isinstance(provider.node, bpy.types.ShaderNodeBump | bpy.types.ShaderNodeNormalMap):
                    recorded(connected, provider)
        else:
            inputs = {
                name: operand(ports[name], port.getType())
                for port in library_node(identifier).getActiveInputs()
                if (name := port.getName()) in ports and (not port.getDefaultGeomPropString() or name in linked)
            }
            output = network.materialx(identifier, **inputs)
            shader = shade.Shader(shade.Output.GetPrim(output))
        scale_lengths(network, shader, definition, export.meters_per_unit)
        return output, open_pbr_preview(shader, definition, sample) if universal else PreviewFields()

    def anisotropic(alpha: object, anisotropy: object, tangent: object, normal: object | None, rotation: object, /) -> tuple[tuple[object, object], object]:
        aspect = scalar("sqrt", scalar("subtract", 1.0, scalar("multiply", scalar("clamp", anisotropy, 0.0, 1.0), 0.9)))
        widths = scalar("divide", alpha, aspect), scalar("multiply", alpha, aspect)
        if rotation == 0.0:
            return widths, tangent
        axis = network.materialx("ND_normal_vector3", space="world") if normal is None else normal
        return widths, network.materialx("ND_rotate3d_vector3", tangent, scalar("multiply", rotation, -360.0), axis)

    def conductor(occurrence: SocketOccurrence, distribution: str, /) -> tuple[object, PreviewFields]:
        identifier, ports = "ND_conductor_bsdf", socket_inputs(occurrence)
        linked = {name.casefold(): held for name, port in ports.items() if name in {"Normal", "Tangent"} for held in sockets.outputs(port)}
        frame = {name: operand(ports[name.title()], "vector3") for name in linked}
        ior, extinction = (operand(ports[name], "color3") for name in ("IOR", "Extinction"))
        roughness, thickness, film_ior = (operand(ports[name], "float") for name in ("Roughness", "Thin Film Thickness", "Thin Film IOR"))
        normal, tangent = frame.get("normal"), frame.get("tangent")
        alpha = scalar("power", scalar("clamp", roughness, 0.0, 1.0), 2.0)
        anisotropy = 0.0 if tangent is None else operand(ports["Anisotropy"], "float")
        widths, axis = ((alpha, alpha), tangent) if anisotropy == 0.0 else anisotropic(alpha, anisotropy, tangent, normal, operand(ports["Rotation"], "float"))
        reflected = network.materialx(
            identifier,
            ior=ior,
            extinction=extinction,
            thinfilm_thickness=thickness,
            thinfilm_ior=film_ior,
            roughness=gf.Vec2f(*widths) if all(isinstance(width, float) for width in widths) else network.materialx("ND_combine2_vector2", *widths),
            **({} if normal is None else {"normal": normal}),
            **({} if axis is None else {"tangent": axis}),
        )
        shader = shade.Shader(shade.Output.GetPrim(reflected))
        for name in ("ior", "extinction"):
            shader.GetInput(name).GetAttr().SetColorSpace(PyOpenColorIO.ROLE_DATA)
        shader.GetPrim().SetCustomDataByKey("blender:conductorDistribution", distribution)
        output = network.materialx("ND_surface", bsdf=reflected)
        if not universal:
            return output, PreviewFields()
        approximated = (*(() if tangent is None else ("anisotropicWidths",)), *(() if thickness == 0.0 else ("thinFilm",)))
        return output, conductor_preview(read(ior), read(extinction), read(roughness), None if normal is None else read(normal), approximated=approximated)

    @cache
    def closure(occurrence: SocketOccurrence, /) -> tuple[object, PreviewFields]:
        match occurrence.node:
            case bpy.types.ShaderNodeBsdfOpenPBR():
                return open_pbr(occurrence)
            case bpy.types.ShaderNodeBsdfMetallic(fresnel_type="PHYSICAL_CONDUCTOR", distribution=distribution):
                return conductor(occurrence, distribution)
            case bpy.types.ShaderNodeMixShader() as node:
                factor, *shaders = occurrence.inputs()
                match tuple(map(sockets.outputs, shaders)):
                    case ((background,), (foreground,)):
                        (back, below), (front, above) = closure(background), closure(foreground)
                        weight = scalar("clamp", operand(factor, "float"), 0.0, 1.0)
                        output = network.materialx("ND_mix_surfaceshader", fg=front, bg=back, mix=weight)
                        return output, area_mix(above, below, read(weight), network.definition("UsdPreviewSurface")) if universal else PreviewFields()
                    case _:
                        raise MaterialXError(node.name, "mix needs one closure behind each shader input")
            case bpy.types.ShaderNodeBsdfTransparent():
                return network.materialx("ND_surface", opacity=0.0), PreviewFields({"opacity": 0.0, "diffuseColor": (0.0, 0.0, 0.0)})
            case node:
                raise MaterialXError(usd.Prim.GetPath(network.owner), node.bl_idname, "unsupported material closure")

    return closure


def author_displacement(export: MaterialExport, root: SocketOccurrence, operand: Callable[[SocketOccurrence, str], object], /, *, universal: bool) -> object | None:
    """Write MaterialX displacement and return its preview offset in stage units when requested."""
    network, method, node = export.network, export.source.displacement_method, root.node
    owner, path = network.owner, usd.Prim.GetPath(network.owner)
    if not isinstance(node, bpy.types.ShaderNodeDisplacement | bpy.types.ShaderNodeVectorDisplacement) or method == "BUMP":
        raise MaterialXError(path, "unsupported displacement mode", node.bl_idname, method)
    ports = socket_inputs(root)
    scalar = partial(scalar_operation, network)
    midlevel, gain = (operand(ports[name], "float") for name in ("Midlevel", "Scale"))
    unit = export.meters_per_unit / float(geom.GetStageMetersPerUnit(usd.Prim.GetStage(owner)))
    match node:
        case bpy.types.ShaderNodeVectorDisplacement(space="TANGENT"):
            offset = network.materialx("ND_subtract_vector3FA", operand(ports["Vector"], "vector3"), midlevel)
            axes = network.shader("ND_separate3_vector3", **{"in": offset})
            tangent, normal, bitangent = (network.output(axes, name) for name in ("outx", "outy", "outz"))
            vector = network.materialx("ND_combine3_vector3", tangent, bitangent, normal)
            output = network.materialx("ND_displacement_vector3", vector, gain)
        case bpy.types.ShaderNodeDisplacement() if not export.source.sockets.outputs(ports["Normal"]):
            normal = scalar("subtract", operand(ports["Height"], "float"), midlevel)
            scale = scalar("multiply", gain, unit / export.meshes.world_scale()) if node.space == "WORLD" else gain
            output = network.materialx("ND_displacement_float", normal, scale)
        case _:
            raise MaterialXError(path, "unsupported displacement frame", node.space)
    connect(shade.Material(owner).CreateDisplacementOutput(CONTEXT), output)
    usd.Prim.SetCustomDataByKey(owner, "blender:displacementMethod", method)
    if not universal:
        return None
    distance = unit if node.space == "WORLD" else export.meshes.world_scale()
    return scalar("multiply", normal, scalar("multiply", gain, distance))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
