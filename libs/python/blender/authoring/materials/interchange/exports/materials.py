"""Complete a material Blender's USD exporter wrote with MaterialX and Preview Surface."""

from collections.abc import Callable
from functools import cache, partial

import bpy
from expression import Error, Ok

from rasm.materials.interchange.bindings import CONTEXT, gf, sdr, shade, THICKNESS, TYPES, usd
from rasm.materials.interchange.exports.closures import author_displacement, closure_author
from rasm.materials.interchange.exports.conventions import resolve_textures
from rasm.materials.interchange.exports.fields import Coordinates, Field, field_textures, Sample
from rasm.materials.interchange.exports.networks import connect, property_type, prune_material
from rasm.materials.interchange.exports.operands import operand_author
from rasm.materials.interchange.exports.preview_surface import author_preview, evaluated, PreviewFields
from rasm.materials.interchange.exports.sampling import operand_field, shader_fields
from rasm.materials.interchange.exports.sources import MaterialExport
from rasm.textures.errors import MaterialXError

# --- [OPERATIONS] -----------------------------------------------------------------------


def export_material(export: MaterialExport, rasterize: Callable[[Field, object, Callable[[str], Coordinates]], Field], /, *, engine: str, retain_materialx: bool, universal: bool) -> None:
    """Authors the closures and displacement Blender's exporter changes or omits, then drops unused shaders.

    Args:
        export: Exported material with the graph and meshes behind it.
        rasterize: Reduces a field to a constant or to a texture sample beside the stage.
        engine: Render engine identifier that selected the active output.
        retain_materialx: Whether the MaterialX network stays beside Preview Surface.
        universal: Whether to author Preview Surface.
    """
    network, source = export.network, export.source
    owner, material = network.owner, shade.Material(network.owner)
    native, _, _ = material.ComputeSurfaceSource(CONTEXT)
    basic, _, _ = material.ComputeSurfaceSource()
    operand, sample = operand_author(export), shader_fields(network.registry, export.meshes.charts, source.spaces)
    resolve_textures(owner, source.spaces, export.meshes.charts.names)
    if "Volume" in source.terminals and not material.GetVolumeOutput(CONTEXT):
        usd.Prim.SetCustomDataByKey(owner, "materialxUnsupportedTerminals", "volume")

    def author_surface() -> PreviewFields:
        if (root := source.terminals.get("Surface")) is None:
            return PreviewFields()
        if source.unsupported or (not source.rebuilt and retain_materialx and (not native or native == basic)):
            raise MaterialXError(material.GetPath(), engine, "native USD changed or omitted the active graph", source.unsupported or root.node.bl_idname)
        if not source.rebuilt:
            return PreviewFields()
        output, fields = closure_author(export, operand, sample, universal=universal)(root)
        connect(material.CreateSurfaceOutput(CONTEXT), output)
        return fields

    surface = author_surface()
    if retain_materialx and (thickness := source.terminals.get("Thickness")) is not None:
        port = material.CreateOutput(THICKNESS, TYPES.Float)
        port.GetAttr().SetCustomDataByKey("unit", "meter")
        connect(port, network.materialx("ND_multiply_float", operand(thickness, "float"), export.meters_per_unit))
    displacement = source.terminals.get("Displacement")
    offset = None if displacement is None else author_displacement(export, displacement, operand, universal=universal)
    if universal and (source.rebuilt or offset is not None):
        publish_preview(export, surface, None if offset is None else partial(operand_field, sample, offset), rasterize, basic, retain_materialx=retain_materialx)
    prune_material(material, retain_materialx=retain_materialx or not material.ComputeSurfaceSource()[0])


def publish_preview(
    export: MaterialExport,
    surface: PreviewFields,
    displacement: Callable[[], Field] | None,
    rasterize: Callable[[Field, object, Callable[[str], Coordinates]], Field],
    basic: object,
    /,
    *,
    retain_materialx: bool,
) -> None:
    """Write the universal Preview Surface and record approximated or omitted inputs."""
    network, rebuilt = export.network, export.source.rebuilt
    path, stage = usd.Prim.GetPath(network.owner), usd.Prim.GetStage(network.owner)
    definition, domain = network.definition("UsdPreviewSurface"), cache(export.meshes.unit_square)

    def reduced(name: str, field: Field, /) -> object:
        kind = property_type(sdr.ShaderNode.GetShaderInput(definition, name))
        match rasterize(field, kind, domain):
            case tuple(color):
                return gf.Vec3f(*color)
            case float(scalar) if kind == TYPES.Int:
                return int(scalar)
            case value:
                return value

    offset = None if displacement is None else evaluated("displacement", displacement)
    values = dict(surface.values) | ({"displacement": offset.ok} if isinstance(offset, Ok) else {})
    results = {name: evaluated(name, partial(reduced, name, field)) for name, field in values.items()}
    published = {name: result.ok for name, result in results.items() if isinstance(result, Ok)}
    failed = (*(fault.message for fault in surface.failed), *(fault.message for result in (offset, *results.values()) if isinstance(result, Error) for fault in result.error))
    if failed and not retain_materialx:
        raise MaterialXError(path, "USD Preview cannot preserve the active fields", failed)
    if rebuilt:
        author_preview(network, published, export.meshes)
        if basic and shade.Shader.GetIdAttr(basic).Get() == "UsdPreviewSurface" and shade.Shader.GetPath(basic).GetParentPath() == path:
            stage.RemovePrim(shade.Shader.GetPath(basic))
    elif not basic and "displacement" in values:
        raise MaterialXError(path, "native Preview omitted its surface")
    elif "displacement" in published:
        author_preview(network, published, export.meshes, terminal=basic)

    original = displacement is not None and any(prim.GetCustomDataByKey("blender:normalBase") == "ORIGINAL" for prim in usd.PrimRange(network.owner))
    sampled = (f"{name} (sampled texture)" for name, value in published.items() if isinstance(value, Sample) and all(value.texture.asset != image.asset for image in field_textures(values[name])))
    approximated = (
        *surface.approximated,
        *(("undisplacedNormalReference",) if original else ()),
        *(("displacementBump",) if displacement is not None and export.source.displacement_method == "BOTH" else ()),
        *(("tangentialDisplacement",) if displacement is not None and isinstance(export.source.terminals["Displacement"].node, bpy.types.ShaderNodeVectorDisplacement) else ()),
        *sampled,
    )
    for name, issues in (("previewUnsupportedInputs", (*surface.unsupported, *failed)), ("previewApproximateInputs", approximated)):
        if issues:
            usd.Prim.SetCustomDataByKey(network.owner, name, ", ".join(dict.fromkeys(issues)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
