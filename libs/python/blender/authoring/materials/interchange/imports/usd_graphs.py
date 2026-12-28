"""Plan editable materials from the composed MaterialX networks of a USD stage."""

from collections.abc import Callable, Mapping
from functools import cache
from graphlib import CycleError, TopologicalSorter
from types import MappingProxyType

from MaterialX.PyMaterialXCore import DISPLACEMENT_SHADER_TYPE_STRING, Input, NodeDef, Output, SURFACE_SHADER_TYPE_STRING, VOLUME_SHADER_TYPE_STRING
from msgspec import Struct
from msgspec.structs import replace

from rasm.materials.interchange.bindings import CONTEXT, geom, gf, sdf, sdr, shade, THICKNESS, TYPES, usd
from rasm.materials.interchange.imports.definitions import Definitions, Instance
from rasm.materials.interchange.imports.materials import material_plan, MaterialPlan
from rasm.materials.interchange.imports.operations import FRAME_AXES, Opinion, PortValue, scalar_term
from rasm.materials.interchange.usd_shaders import authored_layer, color_space, color_space_name, MATERIAL_TERMINALS, materialx_declaration, shader_definition, value_producer, written_by_blender
from rasm.nodes.expressions.values import math
from rasm.records.faults import Outcome
from rasm.records.traversal import reachable
from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.documents import read_document

# --- [TYPES] ----------------------------------------------------------------------------


class PlacedShader(Struct, frozen=True):
    """Composed shader output with its MaterialX declaration and input producers."""

    shader: object
    declaration: NodeDef
    output: Output
    producers: Mapping[str, object | None]


# --- [OPERATIONS] -----------------------------------------------------------------------


def material_plans(definitions: Definitions, /) -> Callable[[object], Outcome[MaterialPlan]]:
    """Returns a planner of composed USD materials that shares translated shaders and plans each material once."""
    resolve = network_values(definitions)

    @cache
    def planned(material: object, /) -> Outcome[MaterialPlan]:
        prim = shade.Material.GetPrim(material)

        def read(name: str, /) -> PortValue | None:
            port = shade.Material.GetOutput(material, THICKNESS) if name == "thickness" else MATERIAL_TERMINALS[name](material, CONTEXT)
            if (root := value_producer(port, terminal=True)) is None:
                return None
            value = resolve(root)
            if name == "thickness":
                unit = definitions.units[port.GetAttr().GetCustomDataByKey("unit")]
                return PortValue(math("MULTIPLY", scalar_term(value.term), unit / definitions.scene_scale))
            return value

        return material_plan(str(prim.GetPath()), read, method=prim.GetCustomDataByKey("blender:displacementMethod"))

    return planned


def network_values(definitions: Definitions, /) -> Callable[[object], PortValue]:
    """Returns a reader of shader outputs that translates each output of the stage once."""
    registry = sdr.Registry()
    document, charts = cache(read_document), cache(mesh_charts)

    @cache
    def opinion(attr: object, /) -> Opinion:
        return Opinion(space=color_space(attr, inherit=False), inherited_space=color_space(attr), unit=usd.Attribute.GetCustomDataByKey(attr, "unit") or "")

    @cache
    def placed(attr: object, /) -> PlacedShader:
        shader = shade.Shader(usd.Attribute.GetPrim(attr))
        declaration = materialx_declaration(shader, shader_definition(registry, shader), definitions.library, document)
        framed = declaration.getNodeString() == "normalmap" and isinstance(shader.GetPrim().GetCustomDataByKey("blender:normalChart"), str)
        producers = {key: None if framed and key in FRAME_AXES[:2] else value_producer(shader.GetInput(key)) for port in declaration.getActiveInputs() for key in (port.getName(),)}
        name = shade.Output(attr).GetBaseName()
        kind = {shade.Tokens.surface: SURFACE_SHADER_TYPE_STRING, shade.Tokens.displacement: DISPLACEMENT_SHADER_TYPE_STRING, shade.Tokens.volume: VOLUME_SHADER_TYPE_STRING}.get(name)
        match declaration.getActiveOutput(name), tuple(output for output in declaration.getActiveOutputs() if output.getType() == kind):
            case (None, (output,)) | (Output() as output, _):
                return PlacedShader(shader, declaration, output, MappingProxyType(producers))
            case _:
                raise MaterialXError(usd.Attribute.GetPath(attr), "missing MaterialX output", name)

    def dependencies(attr: object, /) -> tuple[object, ...]:
        return tuple(producer for producer in placed(attr).producers.values() if producer is not None and shade.Output(producer))

    @cache
    def translated(attr: object, /) -> PortValue:
        node = placed(attr)

        def operand(port: Input, /) -> PortValue:
            producer = node.producers[port.getName()]
            if producer is None:
                return definitions.port_value(port)
            if shade.Output(producer):
                held = translated(producer)
                return replace(held, opinion=held.opinion or opinion(producer))
            return authored_literal(definitions, producer, port.getType(), opinion(producer))

        try:
            return definitions.translate(node.declaration, node.output, operand, instance=placed_instance(node.shader, attr, charts))
        except (MaterialXError, KeyError) as cause:
            raise MaterialXError(usd.Attribute.GetPath(attr), *cause.args) from cause

    def resolve(root: object, /) -> PortValue:
        try:
            *_, value = map(translated, TopologicalSorter({attr: dependencies(attr) for attr in reachable((root,), dependencies)}).static_order())
        except CycleError as cause:
            raise MaterialXError("cyclic MaterialX graph", tuple(map(usd.Attribute.GetPath, cause.args[1]))) from cause
        return value

    return resolve


def mesh_charts(stage: object, /) -> frozenset[str]:
    """Names every UV primvar a mesh of the stage can interpolate."""
    return frozenset(
        uv.GetPrimvarName()
        for prim in usd.Stage.Traverse(stage)
        if geom.Mesh(prim)
        for uv in geom.PrimvarsAPI(prim).FindPrimvarsWithInheritance()
        if uv.GetTypeName() in {TYPES.TexCoord2fArray, TYPES.Float2Array} and uv.GetInterpolation() in {geom.Tokens.vertex, geom.Tokens.faceVarying, geom.Tokens.varying}
    )


def authored_literal(definitions: Definitions, attr: object, kind: str, opinion: Opinion, /) -> PortValue:
    """Reads a static USD value, resolving an asset path against the layer authoring it."""
    match usd.Attribute.Get(attr):
        case sdf.AssetPath(path=path, resolvedPath=resolved):
            found = resolved or (shade.UdimUtils.ResolveUdimPath(path, authored_layer(attr)) if shade.UdimUtils.IsUdimIdentifier(path) else "")
            if path and not found:
                raise MaterialXError("unresolved MaterialX image asset", path)
            return PortValue(found, opinion=opinion)
        case gf.Vec2f() | gf.Vec3f() | gf.Vec4f() as components:
            return definitions.literal(tuple(components), kind, opinion=opinion)
        case value:
            return definitions.literal(value, kind, opinion=opinion)


def placed_instance(shader: object, attr: object, charts: Callable[[object], frozenset[str]], /) -> Instance:
    """Reads the scale, units and recorded settings around a placed shader."""
    prim = shade.Shader.GetPrim(shader)
    stage = prim.GetStage()
    authored = value_producer(shade.Shader.GetInput(shader, "sourceColorSpace"))
    token = usd.Attribute.Get(authored) if authored is not None else ""
    if not isinstance(token, str):
        raise MaterialXError("invalid MaterialX image color space", token)
    return Instance(
        meters_per_unit=geom.GetStageMetersPerUnit(stage),
        blender_authored=written_by_blender(authored_layer(attr)),
        source_space=color_space_name(token),
        metadata=prim.GetCustomDataByKey("blender") or {},
        units={port.GetBaseName(): unit for port in shade.Shader.GetInputs(shader) if (unit := port.GetAttr().GetCustomDataByKey("unit"))},
        charts=lambda: charts(stage),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
